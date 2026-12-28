import Foundation
import Compression
import os

#if canImport(SQLite3)
import SQLite3
#endif

enum DataPortError: LocalizedError {
    case exportFailed(String)
    case importFailed(String)
    case invalidArchive

    var errorDescription: String? {
        switch self {
        case .exportFailed(let msg): return "Export failed: \(msg)"
        case .importFailed(let msg): return "Import failed: \(msg)"
        case .invalidArchive: return "Invalid backup archive"
        }
    }
}

enum CompactBackupCodec {
    static let magic: [UInt8] = [0x43, 0x53, 0x42, 0x31]
    static let maxUncompressedJSONBytes = 256 * 1024 * 1024
    static let maxManifestBytes = 16 * 1024 * 1024
    static let maxImageCount = 100_000

    struct Manifest: Codable {
        struct ImageEntry: Codable {
            let name: String
            let size: Int
        }
        let version: Int
        let jsonSize: Int
        let images: [ImageEntry]
    }

    static func isCompactBackup(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return Array(head) == magic
    }

    static func decode(_ url: URL, imageSink: (String, Data) throws -> Void) throws -> [ClipboardItem] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        try file.seek(toOffset: 0)
        func require(_ count: Int) throws -> Data {
            if count == 0 { return Data() }
            guard count > 0, let bytes = try file.read(upToCount: count), bytes.count == count else {
                throw DataPortError.invalidArchive
            }
            return bytes
        }
        func readU32() throws -> Int {
            try require(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        guard Array(try require(4)) == magic else { throw DataPortError.invalidArchive }
        let manifestRawSize = try readU32()
        let manifestCompressedSize = try readU32()
        guard (1...maxManifestBytes).contains(manifestRawSize),
              (1...maxManifestBytes * 2).contains(manifestCompressedSize) else { throw DataPortError.invalidArchive }
        let manifest = try JSONDecoder().decode(Manifest.self, from: DataCompression.decompress(try require(manifestCompressedSize), expectedSize: manifestRawSize))
        guard manifest.version == 1, (1...maxUncompressedJSONBytes).contains(manifest.jsonSize),
              manifest.images.count <= maxImageCount else { throw DataPortError.invalidArchive }

        var remaining = try readU32()
        var expectedLength = try file.offset() + UInt64(remaining)
        for image in manifest.images {
            guard DataPortService.isSafeImageFileName(image.name),
                  (0...DataPortService.maxImportedImageBytes).contains(image.size) else { throw DataPortError.invalidArchive }
            expectedLength += UInt64(image.size)
        }
        guard length == expectedLength else { throw DataPortError.invalidArchive }
        let input = try InputFilter<Data>(.decompress, using: .lzma) { requested in
            guard remaining > 0 else { return nil }
            let count = min(remaining, requested)
            remaining -= count
            return try require(count)
        }
        let items = try HistoryJSONReader.decode(expectedSize: manifest.jsonSize) {
            try input.readData(ofLength: 64 * 1024)
        }
        guard remaining == 0 else { throw DataPortError.invalidArchive }
        for image in manifest.images {
            try autoreleasepool { try imageSink(image.name, require(image.size)) }
        }
        return items
    }
}

enum HistoryJSONReader {
    private enum Phase { case start, first, next, object, separator, done }

    static func decode(expectedSize: Int? = nil, read: () throws -> Data?) throws -> [ClipboardItem] {
        let decoder = JSONDecoder()
        var items = [ClipboardItem]()
        var ids = Set<UUID>()
        var phase = Phase.start
        var depth = 0
        var quoted = false
        var escaped = false
        var record = Data()
        var total = 0
        while let chunk = try autoreleasepool(invoking: read), !chunk.isEmpty {
            try Task.checkCancellation()
            total += chunk.count
            if let expectedSize, total > expectedSize { throw DataPortError.invalidArchive }
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var start = 0
                for i in bytes.indices {
                    let byte = bytes[i]
                    if phase == .object {
                        if quoted {
                            if escaped { escaped = false }
                            else if byte == 92 { escaped = true }
                            else if byte == 34 { quoted = false }
                        } else if byte == 34 {
                            quoted = true
                        } else if byte == 123 {
                            depth += 1
                        } else if byte == 125 {
                            depth -= 1
                            if depth == 0 {
                                record.append(contentsOf: bytes[start...i])
                                var item = try autoreleasepool { try decoder.decode(ClipboardItem.self, from: record) }
                                if ids.insert(item.id).inserted {
                                    if let name = item.imageFileName, !DataPortService.isSafeImageFileName(name) {
                                        item.imageFileName = nil
                                    }
                                    items.append(item)
                                }
                                record.removeAll(keepingCapacity: record.count <= 128 * 1024)
                                phase = .separator
                            }
                        }
                        continue
                    }
                    switch (phase, byte) {
                    case (_, 9), (_, 10), (_, 13), (_, 32): continue
                    case (.start, 91): phase = .first
                    case (.first, 123), (.next, 123):
                        start = i
                        depth = 1
                        phase = .object
                    case (.separator, 44): phase = .next
                    case (.first, 93), (.separator, 93): phase = .done
                    default: throw DataPortError.invalidArchive
                    }
                }
                if phase == .object { record.append(contentsOf: bytes[start...]) }
            }
        }
        guard phase == .done, expectedSize == nil || total == expectedSize else { throw DataPortError.invalidArchive }
        return items
    }
}

enum HistoryImportSource: Sendable {
    case backup, maccy, alfred
}

enum ImportMode {
    case merge
    case replace
}

final class DataPortService: Sendable {
    static func isSafeImageFileName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "." && name != ".."
            && !name.utf8.contains(0)
            && !name.contains("/")
            && !name.contains("\\")
            && !name.hasPrefix("~")
    }

    private let storageDirectory: URL
    let historyStore: ClipboardHistoryStore
    let imageStore: ClipboardImageStore
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "DataPort")

    init(storageDirectory: URL, historyStore: ClipboardHistoryStore, imageStore: ClipboardImageStore) {
        self.storageDirectory = storageDirectory
        self.historyStore = historyStore
        self.imageStore = imageStore
    }

    static let maxImportedImageBytes = 64 * 1024 * 1024

    func importBackup(from sourceURL: URL, existingItems: [ClipboardItem], mode: ImportMode,
                      stagingImagesAt staging: URL? = nil) throws -> [ClipboardItem] {
        func restoreImage(_ name: String, _ data: Data) throws {
            if let staging {
                try data.write(to: staging.appendingPathComponent(name))
            } else {
                try imageStore.saveImageData(data, fileName: name)
            }
        }

        if CompactBackupCodec.isCompactBackup(sourceURL) {
            let importedItems = try CompactBackupCodec.decode(sourceURL, imageSink: restoreImage)
            switch mode {
            case .replace:
                return importedItems
            case .merge:
                return mergeItems(existing: existingItems, imported: importedItems)
            }
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clipimport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let unzipTask = Process()
        unzipTask.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzipTask.arguments = ["-x", "-k", sourceURL.path, tempDir.path]
        try unzipTask.run()
        unzipTask.waitUntilExit()
        guard unzipTask.terminationStatus == 0 else {
            throw DataPortError.importFailed("ditto exited with status \(unzipTask.terminationStatus)")
        }

        let historyURL = try findFile(named: "history.json", in: tempDir)
        guard let historyURL else {
            throw DataPortError.invalidArchive
        }

        let historyFile = try FileHandle(forReadingFrom: historyURL)
        defer { try? historyFile.close() }
        let importedItems = try HistoryJSONReader.decode { try historyFile.read(upToCount: 64 * 1024) }

        let imagesDir = historyURL.deletingLastPathComponent().appendingPathComponent("images")
        if FileManager.default.fileExists(atPath: imagesDir.path) {
            if let files = try? FileManager.default.contentsOfDirectory(
                at: imagesDir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
            ) {
                for file in files {
                    let name = file.lastPathComponent
                    guard Self.isSafeImageFileName(name),
                          let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          values.isRegularFile == true,
                          let size = values.fileSize, size <= Self.maxImportedImageBytes else { continue }
                    try autoreleasepool {
                        let data = try Data(contentsOf: file, options: .mappedIfSafe)
                        try restoreImage(name, data)
                    }
                }
            }
        }

        switch mode {
        case .replace:
            return importedItems
        case .merge:
            return mergeItems(existing: existingItems, imported: importedItems)
        }
    }

    func importAdditions(from url: URL, source: HistoryImportSource) throws -> [ClipboardItem] {
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        let incoming: [ClipboardItem]
        switch source {
        case .backup:
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            incoming = try importBackup(from: url, existingItems: [], mode: .replace, stagingImagesAt: staging)
        case .maccy: incoming = try importMaccy(from: url, existingItems: [], mode: .replace)
        case .alfred: incoming = try importAlfred(from: url, existingItems: [], mode: .replace)
        }
        guard !incoming.isEmpty else { return [] }
        var texts = Set(incoming.lazy.filter { $0.type != .image }.map(\.text))
        var hashes = Set(incoming.compactMap(\.imageHash))
        var ids = Set(incoming.map(\.id))
        try historyStore.visitSearchCandidates(excluding: []) { item in
            ids.remove(item.id)
            if item.type != .image { texts.remove(item.text) }
            if let hash = item.imageHash { hashes.remove(hash) }
            return !ids.isEmpty
        }
        try Task.checkCancellation()
        var additions = incoming.filter { item in
            guard ids.remove(item.id) != nil else { return false }
            if item.type != .image { return texts.remove(item.text) != nil }
            guard let hash = item.imageHash else { return item.imageFileName != nil || item.imageData != nil }
            return hashes.remove(hash) != nil
        }
        guard !additions.isEmpty else { return [] }
        var restoredNames: [String: String] = [:]
        var savedImages = Set<String>()
        var insertedNames = Set<String>()
        defer {
            for name in savedImages.subtracting(insertedNames) { imageStore.deleteImageFile(named: name) }
        }
        for index in additions.indices {
            guard let name = additions[index].imageFileName else { continue }
            if let restored = restoredNames[name] {
                additions[index].imageFileName = restored
                continue
            }
            let path = staging.appendingPathComponent(name)
            guard files.fileExists(atPath: path.path) else {
                additions[index].imageFileName = nil
                continue
            }
            try autoreleasepool {
                let data = try Data(contentsOf: path, options: .mappedIfSafe)
                var target = name
                if let existing = imageStore.imageData(for: name) {
                    if existing == data {
                        restoredNames[name] = name
                        return
                    }
                    target = UUID().uuidString + "." + path.pathExtension
                }
                try imageStore.saveImageData(data, fileName: target)
                savedImages.insert(target)
                restoredNames[name] = target
                additions[index].imageFileName = target
            }
        }
        let inserted: [ClipboardItem]
        if let store = historyStore as? SQLiteHistoryStore {
            inserted = try store.insertImportedItems(additions)
        } else {
            for item in additions {
                try historyStore.upsertItem(item)
                if let name = item.imageFileName { insertedNames.insert(name) }
            }
            inserted = additions
        }
        insertedNames = Set(inserted.compactMap(\.imageFileName))
        return inserted
    }

    private func mergeItems(existing: [ClipboardItem], imported: [ClipboardItem]) -> [ClipboardItem] {
        var existingContentSet = Set(existing.lazy.filter { $0.type != .image }.map(\.text))
        var existingHashSet = Set(existing.compactMap(\.imageHash))
        var merged = existing

        for item in imported {
            if item.type == .image {
                guard let hash = item.imageHash, !existingHashSet.contains(hash) else { continue }
                existingHashSet.insert(hash)
                merged.append(item)
            } else {
                guard !existingContentSet.contains(item.text) else { continue }
                existingContentSet.insert(item.text)
                merged.append(item)
            }
        }

        return merged.sorted { $0.timestamp > $1.timestamp }
    }

    private func findFile(named name: String, in directory: URL) throws -> URL? {
        let directFile = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: directFile.path) { return directFile }

        if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent == name { return fileURL }
            }
        }
        return nil
    }

    func importMaccy(from dbURL: URL, existingItems: [ClipboardItem], mode: ImportMode) throws -> [ClipboardItem] {
#if canImport(SQLite3)
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw DataPortError.importFailed("Cannot open database at \(dbURL.lastPathComponent)")
        }
        defer { sqlite3_close(db) }

        var chk: OpaquePointer?
        let hasTable = sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name='ZHISTORYITEM'", -1, &chk, nil) == SQLITE_OK
            && sqlite3_step(chk) == SQLITE_ROW
        sqlite3_finalize(chk)
        guard hasTable else {
            throw DataPortError.importFailed("Not a Maccy database: ZHISTORYITEM table not found")
        }

        var stmt: OpaquePointer?
        let sql = "SELECT ZTITLE, ZFIRSTCOPIEDAT, ZNUMBEROFCOPIES, ZPINNED FROM ZHISTORYITEM WHERE ZTITLE IS NOT NULL AND ZTITLE != '' ORDER BY ZLASTCOPIEDAT DESC LIMIT 2000"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DataPortError.importFailed("Failed to query Maccy items")
        }
        defer { sqlite3_finalize(stmt) }

        var imported: [ClipboardItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            let title = String(cString: cStr)
            guard !title.isEmpty else { continue }
            let rawDate = sqlite3_column_double(stmt, 1)
            let timestamp = rawDate > 0 ? Date(timeIntervalSinceReferenceDate: rawDate) : Date()
            let useCount  = max(0, Int(sqlite3_column_int(stmt, 2)))
            let isPinned  = sqlite3_column_int(stmt, 3) != 0
            imported.append(ClipboardItem(content: title, type: .text,
                                          timestamp: timestamp, isPinned: isPinned, useCount: useCount))
        }
        guard !imported.isEmpty else {
            throw DataPortError.importFailed("No text items found in Maccy database")
        }
        return mode == .replace ? imported : mergeItems(existing: existingItems, imported: imported)
#else
        throw DataPortError.importFailed("SQLite3 not available on this platform")
#endif
    }

    func importAlfred(from dbURL: URL, existingItems: [ClipboardItem], mode: ImportMode) throws -> [ClipboardItem] {
#if canImport(SQLite3)
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw DataPortError.importFailed("Cannot open Alfred database at \(dbURL.lastPathComponent)")
        }
        defer { sqlite3_close(db) }

        var chk: OpaquePointer?
        let hasTable = sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name='clipboard'", -1, &chk, nil) == SQLITE_OK
            && sqlite3_step(chk) == SQLITE_ROW
        sqlite3_finalize(chk)
        guard hasTable else {
            throw DataPortError.importFailed("Not an Alfred clipboard database: 'clipboard' table not found")
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT item, ts, app FROM clipboard WHERE item IS NOT NULL ORDER BY ts DESC LIMIT 2000", -1, &stmt, nil) == SQLITE_OK else {
            throw DataPortError.importFailed("Failed to query Alfred items")
        }
        defer { sqlite3_finalize(stmt) }

        var imported: [ClipboardItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            let content = String(cString: cStr)
            guard !content.isEmpty else { continue }
            let ts = sqlite3_column_int64(stmt, 1)
            let timestamp = ts > 0 ? Date(timeIntervalSince1970: Double(ts)) : Date()
            let appName: String? = {
                guard let c = sqlite3_column_text(stmt, 2) else { return nil }
                let s = String(cString: c); return s.isEmpty ? nil : s
            }()
            imported.append(ClipboardItem(content: content, type: .text,
                                          timestamp: timestamp, sourceAppName: appName))
        }
        guard !imported.isEmpty else {
            throw DataPortError.importFailed("No items found in Alfred database")
        }
        return mode == .replace ? imported : mergeItems(existing: existingItems, imported: imported)
#else
        throw DataPortError.importFailed("SQLite3 not available on this platform")
#endif
    }
}

extension String {
    var csvEscaped: String {
        let sanitized: String
        if let first = unicodeScalars.first,
           first == "=" || first == "+" || first == "-" || first == "@" || first == "\t" || first == "\r" {
            sanitized = "'".appending(self)
        } else {
            sanitized = self
        }
        if sanitized.contains(",") || sanitized.contains("\"") || sanitized.contains("\n") {
            return "\"\(sanitized.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return sanitized
    }
}
