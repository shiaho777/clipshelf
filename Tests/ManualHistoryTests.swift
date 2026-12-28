import AppKit
import XCTest
@testable import ClipShelf

@MainActor
final class ManualHistoryTests: XCTestCase {
    private func withHistory(_ run: (ClipboardManager, NSPasteboard, InMemoryClipboardHistoryStore, InMemoryClipboardImageStore) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: url)
        }
        let history = InMemoryClipboardHistoryStore()
        let images = InMemoryClipboardImageStore()
        let manager = ClipboardManager(
            storageDirectory: url, startRuntimeServices: false, historyStore: history,
            imageStore: images, preferencesStore: InMemoryAppPreferencesStore(),
            ocrService: InMemoryOCRService(), pasteboard: board
        )
        manager.ruleEngine.rules = []
        defer { manager.prepareForTermination() }
        try await run(manager, board, history, images)
    }

    func testMultilineTextAppearsBelowPinsWithoutWritingClipboard() async throws {
        try await withHistory { manager, board, history, _ in
            board.setString("unchanged", forType: .string)
            let count = board.changeCount
            let pin = manager.addTextItem(content: "pin", autoPin: true)
            let text = "  手动新增\nsecond line  "
            _ = try await manager.addManualItem(.text(text))
            let item = try await manager.addManualItem(.text(text))
            XCTAssertEqual(manager.items.map(\.id), [pin.id, item.id])
            XCTAssertEqual(item.content, text)
            XCTAssertEqual(item.type, .text)
            XCTAssertEqual(manager.search("second").first?.id, item.id)
            XCTAssertEqual(board.changeCount, count)
            XCTAssertEqual(board.string(forType: .string), "unchanged")
            manager.flushPendingWrites()
            XCTAssertEqual(history.items.map(\.id), [pin.id, item.id])
        }
    }

    func testRulesAndValidationApplyToManualText() async throws {
        try await withHistory { manager, _, _, _ in
            manager.ruleEngine.rules = [ClipboardRule(name: "pin", actions: [.trimWhitespace, .autoPin])]
            let item = try await manager.addManualItem(.text("  note  "))
            XCTAssertEqual(item.content, "note")
            XCTAssertTrue(item.isPinned)
            manager.ruleEngine.rules = [ClipboardRule(name: "discard", actions: [.discard])]
            for (text, expected) in [("\n  \t", ManualHistoryError.empty), ("blocked", .discarded)] {
                do {
                    _ = try await manager.addManualItem(.text(text))
                    XCTFail("Unexpected insert")
                } catch {
                    XCTAssertEqual(error as? ManualHistoryError, expected)
                }
            }
            XCTAssertEqual(manager.items.map(\.id), [item.id])
        }
    }

    func testImageFileAndPastePreserveImageBytesAndDeduplicate() async throws {
        try await withHistory { manager, board, history, images in
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 256, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
            try bytes.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let image = try ManualHistoryImage(source: .file(file))
            XCTAssertEqual(image.width, 1024)
            XCTAssertEqual(image.height, 256)
            XCTAssertLessThanOrEqual(image.preview.width, 680)
            XCTAssertEqual(image.fileExtension, "png")
            _ = try await manager.addManualItem(.image(image))
            board.setData(bytes, forType: .png)
            let count = board.changeCount
            let pasted = try ManualHistoryImage(source: .pasted(from: board))
            let item = try await manager.addManualItem(.image(pasted))
            XCTAssertEqual(item.type, .image)
            XCTAssertNil(item.imageData)
            XCTAssertEqual(manager.items.map(\.id), [item.id])
            XCTAssertEqual(board.changeCount, count)
            let name = try XCTUnwrap(item.imageFileName)
            XCTAssertEqual(images.imageData(for: name), bytes)
            XCTAssertEqual(manager.imageManager.pasteboardPayload(for: item)?.type, .png)
            manager.flushPendingWrites()
            XCTAssertEqual(history.items.first?.imageFileName, name)
        }
    }

    func testFullPinnedHistoryKeepsExistingItems() async throws {
        try await withHistory { manager, _, _, _ in
            manager.maxHistoryCount = 1
            let pin = manager.addTextItem(content: "pin", autoPin: true)
            do {
                _ = try await manager.addManualItem(.text("test"))
                XCTFail("Expected history capacity warning")
            } catch {
                XCTAssertEqual(error as? ManualHistoryError, .full)
            }
            XCTAssertEqual(manager.items.map(\.id), [pin.id])
        }
    }

    func testInvalidImagesAreRejected() throws {
        XCTAssertThrowsError(try ManualHistoryImage(source: .bytes(Data("sample".utf8))))
        XCTAssertThrowsError(try ManualHistoryImage(source: .file(URL(fileURLWithPath: "/"))))
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        board.setString("text", forType: .string)
        XCTAssertThrowsError(try ManualHistoryImage.Source.pasted(from: board))
    }

    func testRevealAfterSearchIncludesNewItemBeyondFirstPage() {
        let pins = (0...ClipboardPanelSearch.renderPageSize).map { ClipboardItem(content: "\($0)", isPinned: true) }
        let item = ClipboardItem(content: "added")
        let search = ClipboardPanelSearch(initialItems: pins)
        let index = search.reveal(item.id, in: pins + [item])
        XCTAssertEqual(index, pins.count)
        XCTAssertEqual(search.page.items.last?.id, item.id)
        XCTAssertNil(search.page.highlighter)
        XCTAssertFalse(search.page.hasMore)
    }
}
