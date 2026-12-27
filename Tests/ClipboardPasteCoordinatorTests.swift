import AppKit
import XCTest
@testable import ClipShelf

@MainActor
final class ClipboardPasteCoordinatorTests: XCTestCase {
    private final class Target: ClipboardPasteTarget {
        let bundleIdentifier: String?
        var isTerminated = false
        var sends = 0
        var fail: (() -> Void)?
        var inspect: (() -> Void)?
        var isCurrent: (() -> Bool)?

        init(_ bundleID: String?) {
            bundleIdentifier = bundleID
        }

        func sendPaste(whileCurrent: @escaping () -> Bool, onFailure: @escaping () -> Void) {
            isCurrent = whileCurrent
            inspect?()
            sends += 1
            fail = onFailure
        }
    }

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

    func testFirstPasteAndChangingTargetsUseTheSameTargetForFormatAndSend() {
        let markdown = Target("md.obsidian")
        let mail = Target("com.apple.mail")
        let unknown = Target(nil)
        var closed = false
        markdown.inspect = { [board] in
            XCTAssertTrue(closed)
            XCTAssertEqual(board.string(forType: .string), "[example.org](https://www.example.org/path)")
        }
        XCTAssertTrue(coordinator.paste(url, to: markdown, beforeSending: { closed = true }))
        XCTAssertTrue(coordinator.paste(url, to: mail))
        XCTAssertNotNil(board.data(forType: .html))
        XCTAssertTrue(coordinator.paste(url, to: unknown))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertNil(board.data(forType: .html))
        XCTAssertEqual([markdown.sends, mail.sends, unknown.sends], [1, 1, 1])
        XCTAssertEqual(writes, 3)
    }

    func testPlainTextCopyOnlyAndDisabledAdaptation() {
        let target = Target("md.obsidian")
        let rich = ClipboardItem(content: url.content, rtfData: Data("rtf".utf8), type: .richText)
        XCTAssertTrue(coordinator.paste(rich, to: target, asPlainText: true))
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertTrue(coordinator.copy(rich))
        XCTAssertEqual(board.data(forType: .rtf), rich.rtfData)
        XCTAssertEqual(board.string(forType: .string), url.content)
        smart = false
        XCTAssertTrue(coordinator.paste(url, to: target))
        XCTAssertEqual(board.string(forType: .string), url.content)
        XCTAssertEqual(target.sends, 2)
    }

    func testQueueAdaptsAndRestoresItemOnDeliveryFailure() {
        let queue = PasteQueue()
        let target = Target("md.obsidian")
        let next = ClipboardItem(content: "next")
        queue.enqueue([url, next])
        coordinator.pasteNext(from: queue, to: target)
        XCTAssertEqual(board.string(forType: .string), "[example.org](https://www.example.org/path)")
        XCTAssertEqual(queue.remaining, 1)
        target.fail?()
        XCTAssertEqual(queue.pendingItemsPrefix(2), [url, next])
        coordinator.pasteNext(from: queue, to: Target("com.apple.mail"))
        XCTAssertNotNil(board.data(forType: .html))
        XCTAssertEqual(queue.dequeueNext(), next)
    }

    func testNewCopyInvalidatesPendingPaste() {
        let target = Target("md.obsidian")
        XCTAssertTrue(coordinator.paste(url, to: target))
        XCTAssertEqual(target.isCurrent?(), true)
        board.clearContents()
        board.setString("new clipboard", forType: .string)
        XCTAssertEqual(target.isCurrent?(), false)
    }

    func testNoTargetAndFailedWriteDoNotSendOrConsumeQueue() {
        let queue = PasteQueue()
        let target = Target("md.obsidian")
        let image = ClipboardItem(type: .image)
        queue.enqueue([image, url])
        board.clearContents()
        board.setString("untouched", forType: .string)
        coordinator.pasteNext(from: queue, to: nil)
        coordinator.pasteNext(from: queue, to: target)
        target.isTerminated = true
        XCTAssertFalse(coordinator.paste(url, to: target))
        XCTAssertEqual(board.string(forType: .string), "untouched")
        XCTAssertEqual(queue.pendingItemsPrefix(2), [image, url])
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(target.sends, 0)
    }
}
