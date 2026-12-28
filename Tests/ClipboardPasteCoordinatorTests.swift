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
        XCTAssertTrue(coordinator.copy(rich, formattingFor: "md.obsidian"))
        XCTAssertEqual(board.data(forType: .rtf), rich.rtfData)
        XCTAssertTrue(coordinator.copy(url, formattingFor: "md.obsidian"))
        XCTAssertEqual(board.string(forType: .string), url.content)
    }

    func testCopyPreservesLinksCommandsCodeAndWhitespace() {
        let samples = [
            "https://www.example.org/path?q=abc&lang=zh#top",
            "  echo \"$HOME\" | grep 'a & b'  \n",
            "func hello() {\r\n\tprint(\"你好\")\r\n}\r\n",
            " \t<Text> & e\u{301} 👩‍💻\n\n"
        ]
        smart = false
        for text in samples {
            XCTAssertTrue(coordinator.copy(ClipboardItem(content: text), formattingFor: "com.apple.Terminal"))
            XCTAssertEqual(board.string(forType: .string).map { Data($0.utf8) }, Data(text.utf8))
            XCTAssertNil(board.data(forType: .html))
            XCTAssertNil(board.data(forType: .rtf))
        }
        XCTAssertEqual(writes, samples.count)
    }

    func testOnlyExplicitPlainTextCopyDropsRichFormatting() {
        let data = Data(#"{\rtf1\ansi\b example}"#.utf8)
        let rich = ClipboardItem(content: "example", rtfData: data, type: .richText)
        XCTAssertTrue(coordinator.copy(rich))
        XCTAssertEqual(board.string(forType: .string), rich.content)
        XCTAssertEqual(board.data(forType: .rtf), data)
        XCTAssertTrue(coordinator.copy(rich, asPlainText: true))
        XCTAssertEqual(board.string(forType: .string), rich.content)
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertTrue(coordinator.copy(rich))
        XCTAssertEqual(board.data(forType: .rtf), data)
    }

    func testOnlyExplicitPlainTextCopyConvertsFilesToPaths() {
        let paths = ["/tmp/A B.txt", "/tmp/文件.txt"]
        let item = ClipboardItem(content: ClipboardContentCodec.encodeFilePaths(paths), type: .fileURL)
        XCTAssertTrue(coordinator.copy(item))
        XCTAssertEqual(board.pasteboardItems?.compactMap { entry in
            entry.string(forType: .fileURL).flatMap { URL(string: $0)?.path }
        }, paths)
        XCTAssertTrue(coordinator.copy(item, asPlainText: true))
        XCTAssertEqual(board.string(forType: .string), paths.joined(separator: "\n"))
        XCTAssertNil(board.data(forType: .fileURL))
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
