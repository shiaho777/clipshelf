import AppKit
import XCTest
@testable import ClipShelf

@MainActor
final class ClipboardPasteCoordinatorTests: XCTestCase {
    private let board = NSPasteboard(name: .init("ClipShelf.PasteTests.\(UUID())"))
    private let url = ClipboardItem(content: "https://www.example.org/path")
    private var smart = true
    private var writes = 0
    private lazy var coordinator = ClipboardPasteCoordinator(
        pasteboard: board, smartPasteEnabled: { [weak self] in self?.smart == true },
        imagePayload: { _ in nil }, didWrite: { [weak self] _, _ in self?.writes += 1 }
    )

    override func tearDown() {
        board.releaseGlobally()
        super.tearDown()
    }

    func testCopyWorksWithoutAnyTargetAndUsesOnlyRequestedFormatting() {
        XCTAssertTrue(coordinator.copy(url))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertTrue(coordinator.copy(url, formattingFor: "md.obsidian"))
        XCTAssertEqual(board.string(forType: .string), "[example.org](https://www.example.org/path)")
        XCTAssertTrue(coordinator.copy(url, formattingFor: "com.apple.mail"))
        XCTAssertNotNil(board.data(forType: .html))
        XCTAssertTrue(coordinator.copy(url))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertNil(board.data(forType: .html))
        XCTAssertEqual(writes, 4)
    }

    func testPlainTextAndDisabledFormattingPreserveOriginalText() {
        let rich = ClipboardItem(content: url.content, rtfData: Data("rtf".utf8), type: .richText)
        XCTAssertTrue(coordinator.copy(rich, asPlainText: true, formattingFor: "md.obsidian"))
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertTrue(coordinator.copy(rich))
        XCTAssertEqual(board.data(forType: .rtf), rich.rtfData)
        smart = false
        XCTAssertTrue(coordinator.copy(url, formattingFor: "md.obsidian"))
        XCTAssertEqual(board.string(forType: .string), url.content)
    }

    func testUnavailableImageLeavesPreviousCopyUntouched() {
        board.clearContents()
        board.setString("untouched", forType: .string)
        let revision = board.changeCount
        XCTAssertFalse(coordinator.copy(ClipboardItem(type: .image)))
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.string(forType: .string), "untouched")
        XCTAssertEqual(writes, 0)
    }
}
