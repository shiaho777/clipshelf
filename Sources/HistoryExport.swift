import AppKit
import UniformTypeIdentifiers

enum HistoryExportFormat: Int, Sendable {
    case backup, csv, markdown, compact

    @MainActor
    func chooseDestination() -> URL? {
        let panel = NSSavePanel()
        let name: String
        switch self {
        case .csv: name = "ClipboardHistory.csv"
        case .markdown: name = "ClipboardHistory.md"
        case .backup: name = "ClipboardBackup.clipbackup"
        case .compact: name = "ClipboardBackup.csb"
        }
        let ext = (name as NSString).pathExtension
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private enum ExportFile {
    static func stage(_ url: URL, write: (URL, URL) throws -> Void) throws {
        let files = FileManager.default
        let directory = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? files.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        try write(output, directory)
        try Task.checkCancellation()
        if files.fileExists(atPath: url.path) {
            _ = try files.replaceItemAt(url, withItemAt: output)
        } else {
            try files.moveItem(at: output, to: url)
        }
    }

    static func write(_ url: URL, body: (FileHandle) throws -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let file = try FileHandle(forWritingTo: url)
        do {
            try body(file)
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
    }

    static func append(_ source: URL, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        while let block = try autoreleasepool(invoking: { try input.read(upToCount: 128 * 1024) }), !block.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: block)
        }
    }
}

extension DataPortService {
    private func visit(_ items: [ClipboardItem]?, richText: Bool, _ body: (ClipboardItem) throws -> Void) throws {
        if items == nil, let sqlite = historyStore as? SQLiteHistoryStore {
            try sqlite.visitExportItems(includeRichText: richText, body)
            return
        }
        let records = try items ?? historyStore.loadItems()
        for item in records where !item.isSensitive {
            try Task.checkCancellation()
            try autoreleasepool { try body(item) }
        }
    }

    private func writeRows(to url: URL, items: [ClipboardItem]?, header: String, row: (ClipboardItem) -> String) throws {
        try ExportFile.stage(url) { output, _ in
            try ExportFile.write(output) { file in
                var buffer = Data(header.utf8)
                try visit(items, richText: false) { item in
                    buffer.append(10)
                    buffer.append(contentsOf: row(item).utf8)
                    if buffer.count >= 64 * 1024 {
                        try file.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: buffer.count <= 128 * 1024)
                    }
                }
                if !buffer.isEmpty { try file.write(contentsOf: buffer) }
            }
        }
    }

    func exportCSV(to url: URL, items: [ClipboardItem]? = nil) throws {
        let formatter = ISO8601DateFormatter()
        let header = "timestamp,type,content,source_app,is_pinned,ocr_text"
        try writeRows(to: url, items: items, header: header) { item in
            let ts = formatter.string(from: item.timestamp)
            let app = (item.sourceAppName ?? "").csvEscaped
            let ocr = (item.ocrText ?? "").csvEscaped
            return "\(ts),\(item.type.rawValue),\(item.content.csvEscaped),\(app),\(item.isPinned ? 1 : 0),\(ocr)"
        }
    }

    func exportMarkdown(to url: URL, items: [ClipboardItem]? = nil) throws {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        let header = "# Clipboard History\n\n| # | Time | Type | Content | App | Pinned |\n|---|------|------|---------|-----|--------|"
        var index = 0
        try writeRows(to: url, items: items, header: header) { item in
            index += 1
            let content = String(item.content.prefix(100))
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "|", with: "\\|")
            let ts = formatter.string(from: item.timestamp)
            return "| \(index) | \(ts) | \(item.type.rawValue) | \(content) | \(item.sourceAppName ?? "-") | \(item.isPinned ? "📌" : "") |"
        }
    }

    private func writeHistory(_ items: [ClipboardItem]?, write: (Data) throws -> Void) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var names = [String]()
        var seen = Set<String>()
        var first = true
        try write(Data([91]))
        try visit(items, richText: true) { item in
            if !first { try write(Data([44])) }
            first = false
            try write(encoder.encode(item))
            if let name = item.imageFileName, Self.isSafeImageFileName(name), seen.insert(name).inserted {
                names.append(name)
            }
        }
        try write(Data([93]))
        return names
    }

    func exportBackup(to url: URL, items: [ClipboardItem]? = nil) throws {
        try ExportFile.stage(url) { output, directory in
            let archive = directory.appendingPathComponent("archive", isDirectory: true)
            let images = archive.appendingPathComponent("images", isDirectory: true)
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            var names = [String]()
            try ExportFile.write(archive.appendingPathComponent("history.json")) { file in
                names = try writeHistory(items) { try file.write(contentsOf: $0) }
            }
            for name in names {
                try Task.checkCancellation()
                try autoreleasepool {
                    try imageStore.imageData(for: name)?.write(to: images.appendingPathComponent(name))
                }
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", archive.path, output.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw DataPortError.exportFailed("ditto exited with status \(process.terminationStatus)")
            }
        }
    }

    func exportCompactBackup(to url: URL, items: [ClipboardItem]? = nil) throws {
        try ExportFile.stage(url) { output, directory in
            let body = directory.appendingPathComponent("history.lzma")
            var jsonSize = 0
            var names = [String]()
            try ExportFile.write(body) { file in
                let filter = XZBlockWriter(file)
                names = try writeHistory(items) { chunk in
                    jsonSize += chunk.count
                    guard jsonSize <= CompactBackupCodec.maxUncompressedJSONBytes else {
                        throw POSIXError(.EFBIG)
                    }
                    try filter.write(chunk)
                }
                try filter.finish()
            }
            typealias Manifest = CompactBackupCodec.Manifest
            var images: [Manifest.ImageEntry] = []
            for name in names {
                try Task.checkCancellation()
                let byteCount: Int?
                if imageStore is FileClipboardImageStore {
                    byteCount = try? imageStore.fileURL(for: name).resourceValues(forKeys: [.fileSizeKey]).fileSize
                } else {
                    byteCount = imageStore.imageData(for: name)?.count
                }
                guard let size = byteCount else { continue }
                guard size <= Self.maxImportedImageBytes, images.count < CompactBackupCodec.maxImageCount else {
                    throw POSIXError(.EFBIG)
                }
                images.append(.init(name: name, size: size))
            }
            let manifest = Manifest(version: 1, jsonSize: jsonSize, images: images)
            let metadata = try JSONEncoder().encode(manifest)
            guard metadata.count <= CompactBackupCodec.maxManifestBytes,
                  let size = try body.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                throw POSIXError(.EFBIG)
            }
            let compressed = try DataCompression.compress(metadata)
            try ExportFile.write(output) { file in
                func writeCount(_ count: Int) throws {
                    guard var length = UInt32(exactly: count)?.littleEndian else { throw POSIXError(.EFBIG) }
                    try withUnsafeBytes(of: &length) { try file.write(contentsOf: $0) }
                }
                try file.write(contentsOf: Data(CompactBackupCodec.magic))
                try writeCount(metadata.count)
                try writeCount(compressed.count)
                try file.write(contentsOf: compressed)
                try writeCount(size)
                try ExportFile.append(body, to: file)
                for image in images {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        guard let data = imageStore.imageData(for: image.name), data.count == image.size else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        try file.write(contentsOf: data)
                    }
                }
            }
        }
    }
}
