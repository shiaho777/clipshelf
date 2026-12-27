import XCTest
@testable import ClipShelf

final class OCRCandidateFilterTests: XCTestCase {

    func testWorkerMessagesKeepFrameBoundariesAndEmptySuccess() throws {
        let pipe = Pipe()
        let utf8 = Data("剪贴板 sample".utf8)
        try OCRMessage.write(utf8, to: pipe.fileHandleForWriting)
        try OCRMessage.write(Data(), to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(try OCRMessage.read(from: pipe.fileHandleForReading, limit: 1024), utf8)
        XCTAssertEqual(try OCRMessage.read(from: pipe.fileHandleForReading, limit: 1024), Data())
        XCTAssertThrowsError(try OCRMessage.read(from: pipe.fileHandleForReading, limit: 1024))
    }

    func testWorkerMessagesRejectTruncationAndExcessiveSizes() throws {
        for invalid in [Data([0, 0, 0]), Data([0, 0, 0, 3, 1]), Data([255, 255, 255, 255])] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: invalid)
            try pipe.fileHandleForWriting.close()
            XCTAssertThrowsError(try OCRMessage.read(from: pipe.fileHandleForReading, limit: 256))
        }
    }

    func testWorkerMapsSavedImageAndReadsNextInlineFrame() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let file = directory.appendingPathComponent("截图 1.png")
        let bytes = Data(repeating: 113, count: 200_000)
        try bytes.write(to: file)
        let pipe = Pipe()
        try OCRMessage.writeImage(.file(file), to: pipe.fileHandleForWriting)
        try OCRMessage.writeImage(.data(Data([2, 3, 4])), to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        let mapped = try OCRMessage.readImage(from: pipe.fileHandleForReading, directory: fd)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mapped, bytes)
        XCTAssertEqual(try OCRMessage.readImage(from: pipe.fileHandleForReading, directory: fd), Data([2, 3, 4]))
    }

    func testWorkerRejectsInvalidFileNamesAndOversizedFrames() throws {
        for name in ["", ".", "..", "/etc/file", "../outside", "a/\u{301}b", "abc\0def"] {
            XCTAssertFalse(OCRMessage.isValidFileName(name))
            let pipe = Pipe()
            let frame = Data([128, 0, 0, UInt8(name.utf8.count)]) + Data(name.utf8)
            try pipe.fileHandleForWriting.write(contentsOf: frame)
            try pipe.fileHandleForWriting.close()
            XCTAssertThrowsError(try OCRMessage.readImage(from: pipe.fileHandleForReading))
        }
        for header in [Data([8, 0, 0, 1]), Data([255, 255, 255, 255]), Data([128, 0, 0, 1, 255])] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: header)
            try pipe.fileHandleForWriting.close()
            XCTAssertThrowsError(try OCRMessage.readImage(from: pipe.fileHandleForReading))
        }
    }

    func testWorkerRejectsMissingSymlinkDirectoryEmptyAndOversizedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let valid = directory.appendingPathComponent("valid")
        try Data([1]).write(to: valid)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: valid)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: false)
        try Data().write(to: directory.appendingPathComponent("empty"))
        let oversized = directory.appendingPathComponent("oversized")
        try Data().write(to: oversized)
        let file = try FileHandle(forWritingTo: oversized)
        try file.truncate(atOffset: UInt64(OCRMessage.imageLimit + 1))
        try file.close()
        let pipe = Pipe()
        for name in ["missing", "link", "folder", "empty", "oversized"] {
            try OCRMessage.writeImage(.file(directory.appendingPathComponent(name)), to: pipe.fileHandleForWriting)
            XCTAssertThrowsError(try OCRMessage.readImage(from: pipe.fileHandleForReading, directory: fd))
        }
        try OCRMessage.writeImage(.file(valid), to: pipe.fileHandleForWriting)
        XCTAssertEqual(try OCRMessage.readImage(from: pipe.fileHandleForReading, directory: fd), Data([1]))
    }

    func testWorkerReadsLargeInlineFrameAcrossPartialWrites() throws {
        let bytes = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
        let pipe = Pipe()
        DispatchQueue.global().async {
            defer { try? pipe.fileHandleForWriting.close() }
            try? OCRMessage.writeImage(.data(bytes), to: pipe.fileHandleForWriting)
        }
        XCTAssertEqual(try OCRMessage.readImage(from: pipe.fileHandleForReading), bytes)
    }

    @MainActor
    func testOCRInputUsesFileReferencesOnlyForDiskBackedImages() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FileClipboardImageStore(storageDirectory: directory)
        let service = InMemoryOCRService()
        let manager = ClipboardImageManager(imageStore: disk, ocrService: service)
        let name = UUID().uuidString + ".png"
        let item = ClipboardItem(type: .image, imageFileName: name)
        XCTAssertEqual(manager.ocrInput(for: item), .file(disk.fileURL(for: name)))
        XCTAssertNil(manager.ocrInput(for: ClipboardItem(type: .image, imageFileName: "../outside")))
        let inline = ClipboardItem(imageData: Data([7]), type: .image, imageFileName: name)
        XCTAssertEqual(manager.ocrInput(for: inline), .data(Data([7])))
        let memory = InMemoryClipboardImageStore()
        try memory.saveImageData(Data([8]), fileName: name)
        let memoryManager = ClipboardImageManager(imageStore: memory, ocrService: service)
        XCTAssertEqual(memoryManager.ocrInput(for: item), .data(Data([8])))
    }

    func testLowConfidenceObservationsAreDropped() {
        let candidates = [
            (string: "place is a shelter", confidence: Float(0.95)),
            (string: "e13·", confidence: Float(0.2)),
            (string: "#Mcdull", confidence: Float(0.88)),
            (string: "+J", confidence: Float(0.1)),
        ]
        XCTAssertEqual(
            OCRCandidateFilter.joinedText(from: candidates),
            "place is a shelter #Mcdull"
        )
    }

    func testAllLowConfidenceReturnsNil() {
        let candidates = [
            (string: "e13·", confidence: Float(0.3)),
            (string: "140₿", confidence: Float(0.1)),
        ]
        XCTAssertNil(OCRCandidateFilter.joinedText(from: candidates))
    }

    func testEmptyInputReturnsNil() {
        XCTAssertNil(OCRCandidateFilter.joinedText(from: []))
    }

    func testExactlyAtThresholdIsKept() {
        let candidates = [(string: "word", confidence: OCRCandidateFilter.minimumConfidence)]
        XCTAssertEqual(OCRCandidateFilter.joinedText(from: candidates), "word")
    }

    func testJustBelowThresholdIsDropped() {
        let candidates = [(string: "word", confidence: OCRCandidateFilter.minimumConfidence - 0.01)]
        XCTAssertNil(OCRCandidateFilter.joinedText(from: candidates))
    }

    func testClearTextPassesThroughUnchanged() {
        let candidates = [
            (string: "Gemini", confidence: Float(0.99)),
            (string: "GitHub Z.ai", confidence: Float(0.97)),
            (string: "Free AI Chat", confidence: Float(0.93)),
        ]
        XCTAssertEqual(
            OCRCandidateFilter.joinedText(from: candidates),
            "Gemini GitHub Z.ai Free AI Chat"
        )
    }

    func testWhitespaceOnlyAfterFilteringReturnsNil() {
        let candidates = [(string: "   ", confidence: Float(0.9))]
        XCTAssertNil(OCRCandidateFilter.joinedText(from: candidates))
    }
}
