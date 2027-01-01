import XCTest
import SwiftUI
@testable import ClipShelf

final class MochiDesignTests: XCTestCase {
    func testMotionUsesExpressiveSprings() {
        XCTAssertEqual(MochiSpring.standard.progress(at: 0), 0)
        XCTAssertGreaterThan(MochiSpring.fast.progress(at: 0.14), 1)
        XCTAssertEqual(MochiSpring.standard.progress(at: 0.46), 1, accuracy: 0.002)
        XCTAssertLessThan(MochiSpring.close.progress(at: 0.14), 1)
        XCTAssertEqual(MochiSpring.press.stiffness, pow(2 * .pi / 0.24, 2), accuracy: 0.001)
    }

    func testPressFollowsPointerAndReleases() {
        let size = CGSize(width: 428, height: 76)
        let centered = MochiPress(at: CGPoint(x: 214, y: 38), size: size)
        XCTAssertEqual(centered.scale.width, 0.94, accuracy: 0.001)
        XCTAssertEqual(centered.offset, .zero)
        let edge = MochiPress(at: CGPoint(x: 428, y: 0), size: size)
        XCTAssertEqual(edge.offset.width, 2 * tanh(1.0), accuracy: 0.001)
        XCTAssertLessThan(edge.offset.height, 0)
        XCTAssertGreaterThan(edge.scale.width, centered.scale.width)
        XCTAssertEqual(MochiPress(at: nil, size: size).scale, CGSize(width: 1, height: 1))
    }

    func testCornersStayWithinBounds() {
        for size in [CGSize(width: 466, height: 478), CGSize(width: 428, height: 76), CGSize(width: 68, height: 34), CGSize(width: 32, height: 32)] {
            for radius: CGFloat in [0, 14, 17, 27, 34, 500] {
                let rect = CGRect(origin: CGPoint(x: 7, y: 9), size: size)
                let path = MochiRectangle(radius: radius).path(in: rect)
                XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
                XCTAssertTrue(rect.insetBy(dx: -0.01, dy: -0.01).contains(path.boundingRect))
                let inset: CGFloat = 0.25
                for x in [rect.minX + inset, rect.maxX - inset] {
                    for y in [rect.minY + inset, rect.maxY - inset] {
                        XCTAssertEqual(path.contains(CGPoint(x: x, y: y)), radius == 0)
                    }
                }
            }
        }
    }

    @MainActor
    func testPressTargetsOnlyTheCardUnderThePointer() {
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 466, height: 478), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.disposeClipboardPanel() }
        let first = MochiPressView(frame: NSRect(x: 19, y: 176, width: 428, height: 76))
        let second = MochiPressView(frame: NSRect(x: 19, y: 92, width: 428, height: 76))
        panel.contentView?.addSubview(first)
        panel.contentView?.addSubview(second)
        var pressed = false
        second.update = { point, _ in pressed = point != nil }
        let point = CGPoint(x: 238, y: 120)
        XCTAssertNil(second.hitTest(point))
        XCTAssertFalse(first.press(point))
        XCTAssertTrue(second.press(point))
        XCTAssertTrue(pressed)
        second.releasePress()
        XCTAssertFalse(pressed)
        XCTAssertEqual(panel.pressTargets.count, 2)
        first.removeFromSuperview()
        XCTAssertEqual(panel.pressTargets.count, 1)
    }

    func testFocusTracksSearchHoverKeyboardAndClearing() {
        let focus = PanelRowFocus()
        focus.index = 2
        XCTAssertEqual(focus.highlight(at: 2), .search)
        XCTAssertEqual(focus.highlight(at: 1), .none)
        focus.hovered = UUID()
        XCTAssertEqual(focus.highlight(at: 2), .none)
        focus.keyboard = true
        XCTAssertEqual(focus.highlight(at: 2), .keyboard)
        focus.index = 3
        XCTAssertEqual(focus.highlight(at: 2), .none)
        XCTAssertEqual(focus.highlight(at: 3), .keyboard)
        focus.index = nil
        XCTAssertEqual(focus.highlight(at: 3), .none)
    }

    @MainActor
    func testMountedRowScrollAndPanelTeardown() {
        final class Document: NSView {
            override var isFlipped: Bool { true }
        }

        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 376, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 352, height: 220))
        let document = Document(frame: NSRect(x: 0, y: 0, width: 352, height: 900))
        let row = MochiPressView(frame: NSRect(x: 0, y: 282, width: 352, height: 76))
        let id = UUID()
        row.itemID = id
        row.update = { _, _ in }
        document.addSubview(row)
        scroll.documentView = document
        panel.contentView?.addSubview(scroll)
        let shortcuts = KeyboardHandlerView(frame: .zero)
        shortcuts.onArrowPressed = { _ in }
        panel.contentView?.addSubview(shortcuts)
        XCTAssertTrue(panel.shortcuts === shortcuts)
        XCTAssertFalse(panel.scrollToRow(UUID(), anchor: 0.32))
        XCTAssertTrue(panel.scrollToRow(id, anchor: 0.32))
        let expected = row.frame.minY - (scroll.contentView.bounds.height - row.frame.height) * 0.32
        XCTAssertEqual(scroll.contentView.bounds.minY, expected, accuracy: 0.5)
        row.setFrameOrigin(.zero)
        XCTAssertTrue(panel.scrollToRow(id, anchor: 0.32))
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.5)
        panel.disposeClipboardPanel()
        XCTAssertNil(row.update)
        XCTAssertNil(shortcuts.onArrowPressed)
        XCTAssertNil(panel.shortcuts)
        XCTAssertEqual(panel.pressTargets.count, 0)
        XCTAssertNil(panel.contentView)
    }

    func testShortSearchRespectsManualHeight() {
        for count in [nil, 0, 1, 2, 3, 525] {
            let value = ShelfMotion.resultHeight(count, preferred: 620, minimum: 400, compact: false)
            XCTAssertEqual(value, count == 1 ? 400 : count == 2 ? 431 : 620)
            XCTAssertEqual(ShelfMotion.resultHeight(count, preferred: 400, minimum: 400, compact: true), 400)
        }
    }

    @MainActor
    func testReplacementSuspendsOldPageUntilCurrentResultsArrive() async {
        let items = [ClipboardItem(content: "shore"), ClipboardItem(content: "forest")]
        let store = InMemoryClipboardHistoryStore()
        store.seed(items)
        let model = ClipboardPanelSearch(initialItems: items)
        let snapshot = ClipboardSearchService.Snapshot(itemByID: ClipboardItemLookup(items: items, offsets: [items[0].id: 0, items[1].id: 1], headShift: 0, additional: [:]), embeddingCache: [:], deletedIDs: [], store: store)
        model.update(snapshot: snapshot, text: "shore", filter: .all, reset: true, debounce: true) { _ in
            XCTFail("Superseded query completed")
        }
        XCTAssertTrue(model.isReplacing)
        XCTAssertEqual(model.page.items, items)
        let result = expectation(description: "Latest page")
        model.update(snapshot: snapshot, text: "forest", filter: .all, reset: true) { page in
            XCTAssertEqual(page.items.map(\.id), [items[1].id])
            result.fulfill()
        }
        await fulfillment(of: [result], timeout: 2)
        XCTAssertFalse(model.isReplacing)
        model.dismiss()
        XCTAssertTrue(model.page.items.isEmpty)
    }

    func testGlassBarLiftAndDirectionalStretch() {
        let start = CGPoint(x: 120, y: 22)
        let press = MochiGlassFlex(width: 320, down: start, finger: start)
        XCTAssertEqual(press.scale.width, 1.05, accuracy: 0.0001)
        XCTAssertEqual(press.scale.height, press.scale.width)
        XCTAssertEqual(press.drift, .zero)
        let drag = MochiGlassFlex(width: 320, down: start, finger: CGPoint(x: 1000, y: 22))
        XCTAssertGreaterThan(drag.scale.width, press.scale.width)
        XCTAssertLessThan(drag.scale.height, press.scale.height)
        XCTAssertEqual(drag.scale.width + drag.scale.height, 2.1, accuracy: 0.0001)
        XCTAssertTrue((0.8...1).contains(drag.drift.width))
        XCTAssertEqual(drag.drift.height, 0)
    }

    func testDialogReversesWithoutLosingScaleAlphaOrVelocity() {
        var motion = MochiDialogMotion()
        XCTAssertEqual(motion.scale, 1.12)
        XCTAssertEqual(motion.alpha, 0)
        for delay in [0.05, 0.025, 0.09, 0.06] {
            XCTAssertFalse(motion.advance(by: delay))
            let before = (motion.scale, motion.alpha, motion.velocity)
            motion.reverse()
            XCTAssertEqual(motion.scale, before.0, accuracy: 0.00001)
            XCTAssertEqual(motion.alpha, before.1, accuracy: 0.00001)
            XCTAssertEqual(motion.velocity, before.2)
        }
        XCTAssertTrue(motion.advance(by: 1))
        XCTAssertEqual(motion.scale, 1, accuracy: 0.00001)
        XCTAssertEqual(motion.alpha, 1, accuracy: 0.00001)
        motion.reverse()
        XCTAssertTrue(motion.advance(by: 0.2))
        XCTAssertEqual(motion.scale, 0.94, accuracy: 0.00001)
        XCTAssertEqual(motion.alpha, 0)
    }

    func testReducedMotionAndImmediateDialogReversal() {
        var motion = MochiDialogMotion()
        motion.reverse()
        XCTAssertTrue(motion.advance(by: 0))
        XCTAssertEqual(motion.alpha, 0)
        motion.reverse()
        XCTAssertTrue(motion.advance(by: 0, reduced: true))
        XCTAssertEqual(motion.scale, 1)
        XCTAssertEqual(motion.alpha, 1)
        motion.reverse()
        XCTAssertTrue(motion.advance(by: 0, reduced: true))
        XCTAssertEqual(motion.alpha, 0)
    }

    func testDiscardClearsBothDraftModes() {
        let draft = AddHistoryDraft()
        draft.text = "unsaved"
        draft.isImage = true
        draft.clear()
        XCTAssertTrue(draft.text.isEmpty)
        XCTAssertFalse(draft.isImage)
        XCTAssertNil(draft.image)
    }
}
