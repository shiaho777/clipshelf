import AppKit
import XCTest
@testable import ClipShelf

@MainActor
final class ClipboardPasteCoordinatorTests: XCTestCase {
    private let board = NSPasteboard(name: .init("ClipShelf.PasteTests.\(UUID())"))
    private var writes = 0
    private lazy var coordinator = ClipboardPasteCoordinator(
        pasteboard: board,
        imagePayload: { _ in nil },
        didWrite: { [weak self] _ in self?.writes += 1 }
    )

    override func tearDown() {
        board.releaseGlobally()
        super.tearDown()
    }

    func testCopyPreservesLinksCommandsCodeAndWhitespace() {
        let samples = [
            "https://www.example.org/path?q=abc&lang=zh#top",
            "  echo \"$HOME\" | grep 'a & b'  \n",
            "func hello() {\r\n\tprint(\"你好\")\r\n}\r\n",
            " \t<Text> & e\u{301} 👩‍💻\n\n"
        ]
        for text in samples {
            XCTAssertTrue(coordinator.copy(ClipboardItem(content: text)))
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
