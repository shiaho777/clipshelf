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

@MainActor
final class PanelPasteTests: XCTestCase {
    private let target: pid_t = 3842

    func testClickAndReturnRequireBothPreferenceAndPermission() {
        let selection = PanelAction.selection(plainText: false)
        XCTAssertTrue(selection.shouldPaste(enabled: true, trusted: true))
        XCTAssertFalse(selection.shouldPaste(enabled: false, trusted: true))
        XCTAssertFalse(selection.shouldPaste(enabled: true, trusted: false))
        XCTAssertFalse(PanelAction.copy.shouldPaste(enabled: true, trusted: true))
        let plain = PanelAction.selection(plainText: true)
        XCTAssertEqual(plain, .copyPlainText)
        XCTAssertFalse(plain.shouldPaste(enabled: true, trusted: true))
    }

    func testMouseSelectionUsesOnlyTheClickModifiers() throws {
        for flags: NSEvent.ModifierFlags in [[], .command, .option] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0
            ))
            XCTAssertEqual(PanelAction.click(click), flags == .option ? .copyPlainText : .select)
        }
        XCTAssertEqual(PanelAction.click(nil), .select)
    }

    func testWaitsForPreviousApplicationAndSendsExactlyOnce() async {
        let board = NSPasteboard(name: .init("ClipShelf.AutoPaste.\(UUID())"))
        defer { board.releaseGlobally() }
        let coordinator = ClipboardPasteCoordinator(
            pasteboard: board, smartPasteEnabled: { true }, imagePayload: { _ in nil }, didWrite: { _, _ in }
        )
        let item = ClipboardItem(content: "https://example.org/notes")
        XCTAssertTrue(coordinator.copy(item, formattingFor: "md.obsidian"))
        let request = PanelPaste(targetPID: target, changeCount: board.changeCount)
        var foreground: [pid_t?] = [ProcessInfo.processInfo.processIdentifier, nil]
        var sent: [pid_t] = []
        let outcome = await request.deliver(
            frontmost: { foreground.isEmpty ? self.target : foreground.removeFirst() },
            targetRunning: { true }, currentChangeCount: { board.changeCount }, canPost: { true }
        ) { pid in
            XCTAssertEqual(board.string(forType: .string), "[example.org](https://example.org/notes)")
            sent.append(pid)
            return true
        }
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent, [target])
    }

    func testClipboardReplacementPreventsStalePaste() async {
        let board = NSPasteboard(name: .init("ClipShelf.AutoPaste.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("selected", forType: .string)
        let request = PanelPaste(targetPID: target, changeCount: board.changeCount)
        board.clearContents()
        board.setString("new copy", forType: .string)
        let result = await request.deliver(
            frontmost: { self.target }, targetRunning: { true },
            currentChangeCount: { board.changeCount }, canPost: { true }
        ) { _ in XCTFail("Unexpected paste"); return false }
        XCTAssertEqual(result, .clipboardChanged)
        XCTAssertEqual(board.string(forType: .string), "new copy")
    }

    func testDoesNotSendToAnotherAppOrWhenInputBlocked() async {
        for (front, running, allowed) in [(target + 1, true, true), (target, false, true), (target, true, false)] {
            let result = await PanelPaste(targetPID: target, changeCount: 1).deliver(
                frontmost: { front }, targetRunning: { running },
                currentChangeCount: { 1 }, canPost: { allowed }
            ) { _ in XCTFail("Unexpected paste"); return false }
            XCTAssertEqual(result, .manual)
        }
    }

    func testDestinationChangesDuringPermissionCheck() async {
        var front = target
        let result = await PanelPaste(targetPID: target, changeCount: 1).deliver(
            frontmost: { front }, targetRunning: { true }, currentChangeCount: { 1 },
            canPost: { front += 1; return true }
        ) { _ in XCTFail("Unexpected paste"); return false }
        XCTAssertEqual(result, .manual)
    }

    func testExpiredRequestAndFailedKeyCreationFallBackToCopy() async {
        for expired in [true, false] {
            let now = ContinuousClock.now.advanced(by: expired ? .seconds(-1) : .zero)
            var attempts = 0
            let result = await PanelPaste(targetPID: target, changeCount: 1, now: now).deliver(
                frontmost: { self.target }, targetRunning: { true },
                currentChangeCount: { 1 }, canPost: { true }
            ) { _ in attempts += 1; return false }
            XCTAssertEqual(result, .manual)
            XCTAssertEqual(attempts, expired ? 0 : 1)
        }
    }

    func testReopeningCancelsPendingPaste() async {
        let task = Task { @MainActor in
            await PanelPaste(targetPID: self.target, changeCount: 1).deliver(
                frontmost: { self.target }, targetRunning: { true },
                currentChangeCount: { 1 }, canPost: { true }
            ) { _ in XCTFail("Unexpected paste"); return false }
        }
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
    }
}
