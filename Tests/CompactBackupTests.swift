import XCTest
import AppKit
@testable import ClipShelf

final class DataCompressionTests: XCTestCase {
    func testBlockWriterMatchesOriginalDecoderAcrossUnalignedInput() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let file = try FileHandle(forWritingTo: url)
        let writer = XZBlockWriter(file)
        let prefix = Data(String(repeating: "记录 with \\ and \"\n", count: 70000).utf8)
        var suffix = Data(count: 1_100_007)
        suffix.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try writer.write(prefix)
        try writer.write(Data())
        try writer.write(suffix)
        try writer.finish()
        try file.close()
        let original = prefix + suffix
        let compressed = try Data(contentsOf: url)
        XCTAssertEqual(try DataCompression.decompress(compressed, expectedSize: original.count), original)
    }

    func testRoundTripRepetitiveText() throws {
        let original = Data(String(repeating: "clipboard history line\n", count: 5_000).utf8)
        let compressed = try DataCompression.compress(original)
        XCTAssertLessThan(compressed.count, original.count / 10)
        let restored = try DataCompression.decompress(compressed, expectedSize: original.count)
        XCTAssertEqual(restored, original)
    }

    func testEmptyDataRoundTrip() throws {
        let compressed = try DataCompression.compress(Data())
        XCTAssertEqual(compressed.count, 0)
        XCTAssertEqual(try DataCompression.decompress(compressed, expectedSize: 0), Data())
    }

    func testRandomDataRoundTrip() throws {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        let original = Data(bytes)
        let compressed = try DataCompression.compress(original)
        let restored = try DataCompression.decompress(compressed, expectedSize: original.count)
        XCTAssertEqual(restored, original)
    }

    func testTruncatedStreamNeverYieldsFullData() throws {
        let original = Data(String(repeating: "abc", count: 1_000).utf8)
        let compressed = try DataCompression.compress(original)
        let truncated = Data(compressed.prefix(compressed.count / 2))
        if let restored = try? DataCompression.decompress(truncated, expectedSize: original.count) {
            XCTAssertNotEqual(restored, original)
        }
    }

    func testWrongExpectedSizeThrows() throws {
        let original = Data(String(repeating: "abc", count: 1_000).utf8)
        let compressed = try DataCompression.compress(original)
        XCTAssertThrowsError(try DataCompression.decompress(compressed, expectedSize: original.count + 1))
    }
}

final class CompactBackupTests: XCTestCase {
    private var tempDir: URL!
    private var imageStore: InMemoryClipboardImageStore!
    private var service: DataPortService!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        imageStore = InMemoryClipboardImageStore()
        service = DataPortService(
            storageDirectory: tempDir,
            historyStore: InMemoryClipboardHistoryStore(),
            imageStore: imageStore
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makePNG() -> Data {
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        return image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .png, properties: [:]) ?? Data()
    }

    private func makeItems() -> [ClipboardItem] {
        var items = (0..<200).map { i in
            ClipboardItem(content: "backup item \(i) with some repeated text", type: .text, sourceAppName: "Safari")
        }
        let png = makePNG()
        try? imageStore.saveImageData(png, fileName: "img-0.png")
        items.append(ClipboardItem(content: "", imageData: nil, type: .image, imageHash: "h0", imageFileName: "img-0.png"))
        items.append(ClipboardItem(content: "secret", type: .text, isSensitive: true))
        return items
    }

    func testJSONFramingPreservesEscapedObjectsAcrossSingleByteReads() throws {
        let item = ClipboardItem(content: "}{[] \\\" , \n 中文 👩🏽‍💻 \\\\", type: .text)
        let second = ClipboardItem(content: "second", type: .text)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode([item, item, second])
        var cursor = data.startIndex
        let decoded = try HistoryJSONReader.decode(expectedSize: data.count) {
            guard cursor < data.endIndex else { return nil }
            defer { cursor += 1 }
            return data[cursor...cursor]
        }
        XCTAssertEqual(decoded, [item, second])
    }

    func testJSONFramingRejectsTruncationAndExtraRecords() throws {
        let record = String(decoding: try JSONEncoder().encode(ClipboardItem(content: "ok", type: .text)), as: UTF8.self)
        for text in ["", "[", "[\(record)", "[\(record)\(record)]", "[\(record),]", "[]x"] {
            var data: Data? = Data(text.utf8)
            XCTAssertThrowsError(try HistoryJSONReader.decode {
                defer { data = nil }
                return data
            })
        }
    }

    func testMergedImagesCannotReplaceExistingFilesOrStageDuplicateRows() throws {
        let url = tempDir.appendingPathComponent("merge.csb")
        let item = ClipboardItem(type: .image, imageHash: "new", imageFileName: "photo.png")
        let oldBytes = Data([1, 2, 3])
        let newBytes = Data([4, 5, 6])
        try imageStore.saveImageData(newBytes, fileName: "photo.png")
        try service.exportCompactBackup(to: url, items: [item, item])
        try imageStore.saveImageData(oldBytes, fileName: "photo.png")
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        let importer = DataPortService(storageDirectory: tempDir, historyStore: store, imageStore: imageStore)
        let first = try importer.importAdditions(from: url, source: .backup)
        XCTAssertEqual(first.count, 1)
        let name = try XCTUnwrap(first.first?.imageFileName)
        XCTAssertNotEqual(name, "photo.png")
        XCTAssertEqual(imageStore.imageData(for: name), newBytes)
        XCTAssertEqual(imageStore.imageData(for: "photo.png"), oldBytes)
        XCTAssertTrue(try importer.importAdditions(from: url, source: .backup).isEmpty)
        XCTAssertEqual(try store.itemCount(), 1)
    }

    func testStreamingSQLiteExportPreservesOrderAndSkipsSensitiveRows() throws {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        var records = makeItems()
        let rtf = Data(repeating: 0x41, count: 96 * 1024)
        records.append(ClipboardItem(content: "pinned", rtfData: rtf, type: .richText, isPinned: true))
        try store.saveItems(records)
        let exporter = DataPortService(storageDirectory: tempDir, historyStore: store, imageStore: imageStore)
        let ordered = try store.loadItems().filter { !$0.isSensitive }
        XCTAssertEqual(ordered.first?.rtfData, rtf)
        var ids: [UUID] = []
        try store.visitExportItems(includeRichText: false) { row in
            XCTAssertNil(row.rtfData)
            ids.append(row.id)
        }
        XCTAssertEqual(ids, ordered.map(\.id))
        for ext in ["csv", "md", "clipbackup", "csb"] {
            let url = tempDir.appendingPathComponent("stream.\(ext)")
            let reference = tempDir.appendingPathComponent("reference.\(ext)")
            try Data("previous file".utf8).write(to: url)
            if ext == "csv" {
                try exporter.exportCSV(to: url)
                try service.exportCSV(to: reference, items: ordered)
            } else if ext == "md" {
                try exporter.exportMarkdown(to: url)
                try service.exportMarkdown(to: reference, items: ordered)
            } else {
                if ext == "csb" {
                    try exporter.exportCompactBackup(to: url)
                } else {
                    try exporter.exportBackup(to: url)
                }
                let imported = try service.importBackup(from: url, existingItems: [], mode: .replace)
                XCTAssertEqual(imported, ordered)
                continue
            }
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: reference))
        }
    }

    func testExportReadFailureDoesNotOverwriteExistingFile() throws {
        let directory = tempDir.appendingPathComponent("database")
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let exporter = DataPortService(storageDirectory: directory, historyStore: store, imageStore: imageStore)
        let original = Data("keep this version".utf8)
        let url = tempDir.appendingPathComponent("previous.csb")
        try original.write(to: url)
        try FileManager.default.moveItem(at: directory, to: tempDir.appendingPathComponent("moved"))
        XCTAssertThrowsError(try exporter.exportCompactBackup(to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testCompactRoundTripPreservesItemsAndImages() throws {
        let items = makeItems()
        let url = tempDir.appendingPathComponent("backup.csb")
        try service.exportCompactBackup(to: url, items: items)
        XCTAssertTrue(CompactBackupCodec.isCompactBackup(url))

        let freshImageStore = InMemoryClipboardImageStore()
        let freshService = DataPortService(storageDirectory: tempDir, historyStore: InMemoryClipboardHistoryStore(), imageStore: freshImageStore)
        let imported = try freshService.importBackup(from: url, existingItems: [], mode: .replace)
        XCTAssertEqual(imported.count, items.filter { !$0.isSensitive }.count)
        XCTAssertFalse(imported.contains(where: { $0.isSensitive }))
        XCTAssertNotNil(freshImageStore.imageData(for: "img-0.png"))
        XCTAssertEqual(freshImageStore.imageData(for: "img-0.png"), imageStore.imageData(for: "img-0.png"))
    }

    func testCompactBackupSmallerThanLegacyZip() throws {
        let items = makeItems()
        let compactURL = tempDir.appendingPathComponent("compact.csb")
        let zipURL = tempDir.appendingPathComponent("legacy.clipbackup")
        try service.exportCompactBackup(to: compactURL, items: items)
        try service.exportBackup(to: zipURL, items: items)
        let compactSize = try Data(contentsOf: compactURL).count
        let zipSize = try Data(contentsOf: zipURL).count
        XCTAssertLessThan(compactSize, zipSize)
    }

    func testLegacyZipStillImports() throws {
        let items = makeItems()
        let zipURL = tempDir.appendingPathComponent("legacy.clipbackup")
        try service.exportBackup(to: zipURL, items: items)
        XCTAssertFalse(CompactBackupCodec.isCompactBackup(zipURL))
        let imported = try service.importBackup(from: zipURL, existingItems: [], mode: .replace)
        XCTAssertEqual(imported.count, items.filter { !$0.isSensitive }.count)
    }

    func testCorruptedCompactThrows() throws {
        let items = makeItems()
        let url = tempDir.appendingPathComponent("bad.csb")
        try service.exportCompactBackup(to: url, items: items)
        var data = try Data(contentsOf: url)
        data.removeLast(8)
        let badURL = tempDir.appendingPathComponent("bad2.csb")
        try data.write(to: badURL)
        XCTAssertThrowsError(try service.importBackup(from: badURL, existingItems: [], mode: .replace))
    }

    func testForeignFileRejectedAsCompact() throws {
        let url = tempDir.appendingPathComponent("foreign.csb")
        try Data("not a backup at all".utf8).write(to: url)
        XCTAssertFalse(CompactBackupCodec.isCompactBackup(url))
    }

    func testSizeComparisonReport() throws {
        let uniqueItems = (0..<2_000).map { i in
            ClipboardItem(content: "history entry \(i): the quick brown fox jumps over the lazy dog, copied from Safari", type: .text, sourceAppName: "Safari")
        }
        let repetitiveItems = (0..<2_000).map { i in
            ClipboardItem(content: "same copied line repeated across history \(i % 20)", type: .text, sourceAppName: "Safari")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let uniqueCompact = tempDir.appendingPathComponent("unique.csb")
        let uniqueZip = tempDir.appendingPathComponent("unique.clipbackup")
        try service.exportCompactBackup(to: uniqueCompact, items: uniqueItems)
        try service.exportBackup(to: uniqueZip, items: uniqueItems)
        let uniqueRaw = try encoder.encode(uniqueItems).count
        let uniqueCompactSize = try Data(contentsOf: uniqueCompact).count
        let uniqueZipSize = try Data(contentsOf: uniqueZip).count

        let repCompact = tempDir.appendingPathComponent("rep.csb")
        try service.exportCompactBackup(to: repCompact, items: repetitiveItems)
        let repRaw = try encoder.encode(repetitiveItems).count
        let repCompactSize = try Data(contentsOf: repCompact).count

        print("SIZE_REPORT uniqueRaw=\(uniqueRaw) uniqueZip=\(uniqueZipSize) uniqueCompact=\(uniqueCompactSize) repRaw=\(repRaw) repCompact=\(repCompactSize)")
        XCTAssertLessThan(uniqueCompactSize, uniqueRaw / 5)
        XCTAssertLessThan(uniqueCompactSize, uniqueZipSize)
        XCTAssertLessThan(repCompactSize, repRaw / 10)
    }

    func testMergeDeduplicatesByText() throws {
        let items = Array(makeItems().prefix(5))
        let url = tempDir.appendingPathComponent("merge.csb")
        try service.exportCompactBackup(to: url, items: items)
        let imported = try service.importBackup(from: url, existingItems: items, mode: .merge)
        XCTAssertEqual(imported.count, items.count)
    }
}