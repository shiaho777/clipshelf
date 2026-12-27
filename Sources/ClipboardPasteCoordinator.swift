import AppKit

@MainActor
protocol ClipboardPasteTarget: AnyObject {
    var bundleIdentifier: String? { get }
    var isTerminated: Bool { get }
    func sendPaste(whileCurrent: @escaping () -> Bool, onFailure: @escaping () -> Void)
}

extension NSRunningApplication: ClipboardPasteTarget {
    func sendPaste(whileCurrent: @escaping () -> Bool, onFailure: @escaping () -> Void) {
        PasteEngine.shared.paste(into: self, whileCurrent: whileCurrent, onFailure: onFailure)
    }
}

@MainActor
final class ClipboardPasteCoordinator {
    private let pasteboard: NSPasteboard
    private let smartPasteEnabled: () -> Bool
    private let imagePayload: (ClipboardItem) -> ClipboardImagePasteboardPayload?
    private let didWrite: (ClipboardItem, String?) -> Void
    private var providers: [NSPasteboardItemDataProvider] = []

    init(
        pasteboard: NSPasteboard,
        smartPasteEnabled: @escaping () -> Bool,
        imagePayload: @escaping (ClipboardItem) -> ClipboardImagePasteboardPayload?,
        didWrite: @escaping (ClipboardItem, String?) -> Void
    ) {
        self.pasteboard = pasteboard
        self.smartPasteEnabled = smartPasteEnabled
        self.imagePayload = imagePayload
        self.didWrite = didWrite
    }

    @discardableResult
    func copy(_ item: ClipboardItem) -> Bool {
        write(item, target: nil, asPlainText: false)
    }

    @discardableResult
    func paste(
        _ item: ClipboardItem,
        to target: ClipboardPasteTarget?,
        asPlainText: Bool = false,
        beforeSending: () -> Void = {},
        onFailure: @escaping () -> Void = {}
    ) -> Bool {
        guard let target, !target.isTerminated else {
            onFailure()
            UserNotifier.shared.show(LanguageManager.shared.l("paste.failed.noTarget"), kind: .warning)
            return false
        }
        guard write(item, target: target, asPlainText: asPlainText) else {
            onFailure()
            UserNotifier.shared.show(LanguageManager.shared.l("paste.failed.copy"), kind: .warning)
            return false
        }
        let revision = pasteboard.changeCount
        beforeSending()
        target.sendPaste(whileCurrent: { [pasteboard] in pasteboard.changeCount == revision }, onFailure: onFailure)
        return true
    }

    func pasteNext(from queue: PasteQueue, to target: ClipboardPasteTarget?) {
        guard let item = queue.dequeueNext() else { return }
        paste(item, to: target, onFailure: { queue.requeueFront(item) })
    }

    private func write(_ item: ClipboardItem, target: ClipboardPasteTarget?, asPlainText: Bool) -> Bool {
        let result = ClipboardPasteboardWriter.write(
            item: item,
            to: pasteboard,
            autoPaste: target != nil,
            asPlainText: asPlainText,
            smartPasteEnabled: smartPasteEnabled(),
            targetBundleID: target?.bundleIdentifier,
            imagePayload: { self.imagePayload(item) }
        )
        guard result.didWrite else { return false }
        providers = result.retainedProviders
        didWrite(item, result.smartPasteDescription)
        return true
    }
}
