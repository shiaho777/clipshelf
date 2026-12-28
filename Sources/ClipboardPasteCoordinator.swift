import AppKit

@MainActor
final class ClipboardPasteCoordinator {
    private let pasteboard: NSPasteboard
    private let imagePayload: (ClipboardItem) -> ClipboardImagePasteboardPayload?
    private let didWrite: (ClipboardItem) -> Void
    private var provider: NSPasteboardItemDataProvider?

    init(
        pasteboard: NSPasteboard,
        imagePayload: @escaping (ClipboardItem) -> ClipboardImagePasteboardPayload?,
        didWrite: @escaping (ClipboardItem) -> Void
    ) {
        self.pasteboard = pasteboard
        self.imagePayload = imagePayload
        self.didWrite = didWrite
    }

    @discardableResult
    func copy(_ item: ClipboardItem, asPlainText: Bool = false) -> Bool {
        let result = ClipboardPasteboardWriter.write(
            item: item,
            to: pasteboard,
            asPlainText: asPlainText,
            imagePayload: { self.imagePayload(item) }
        )
        guard result.didWrite else { return false }
        provider = result.provider
        didWrite(item)
        return true
    }
}
