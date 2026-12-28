import AppKit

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
    func copy(_ item: ClipboardItem, asPlainText: Bool = false, formattingFor bundleID: String? = nil) -> Bool {
        let result = ClipboardPasteboardWriter.write(
            item: item,
            to: pasteboard,
            asPlainText: asPlainText,
            smartPasteEnabled: smartPasteEnabled(),
            targetBundleID: bundleID,
            imagePayload: { self.imagePayload(item) }
        )
        guard result.didWrite else { return false }
        providers = result.retainedProviders
        didWrite(item, result.smartPasteDescription)
        return true
    }
}
