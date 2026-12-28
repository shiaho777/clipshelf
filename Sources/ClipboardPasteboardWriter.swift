import Foundation
import AppKit

enum ClipboardPasteboardWriter {
    struct WriteResult {
        var provider: NSPasteboardItemDataProvider?
        let didWrite: Bool
    }

    static func write(
        item: ClipboardItem,
        to pasteboard: NSPasteboard,
        asPlainText: Bool,
        imagePayload: (() -> ClipboardImagePasteboardPayload?)?
    ) -> WriteResult {
        if asPlainText, item.type != .image {
            pasteboard.clearContents()
            let text = item.type == .fileURL ? item.filePaths.joined(separator: "\n") : item.content
            let wrote = pasteboard.setString(text, forType: .string)
            return WriteResult(didWrite: wrote)
        }

        switch item.type {
        case .image:
            guard let payload = imagePayload?() else {
                return WriteResult(didWrite: false)
            }
            if let provider = payload.dataProvider {
                let pasteboardItem = NSPasteboardItem()
                guard pasteboardItem.setDataProvider(provider, forTypes: [payload.type]) else {
                    return WriteResult(didWrite: false)
                }
                pasteboard.clearContents()
                let wrote = pasteboard.writeObjects([pasteboardItem]) && pasteboard.types?.contains(payload.type) == true
                return WriteResult(provider: wrote ? provider : nil, didWrite: wrote)
            }
            guard let data = payload.data else { return WriteResult(didWrite: false) }
            pasteboard.clearContents()
            return WriteResult(didWrite: pasteboard.setData(data, forType: payload.type))
        case .richText, .text:
            pasteboard.clearContents()
            var wrote = false
            if item.type == .richText, let rtfData = item.rtfData {
                wrote = pasteboard.setData(rtfData, forType: .rtf)
            }
            wrote = pasteboard.setString(item.content, forType: .string) || wrote
            return WriteResult(didWrite: wrote)
        case .fileURL:
            let fileURLs = item.filePaths.compactMap { URL(fileURLWithPath: $0) as NSURL }
            guard !fileURLs.isEmpty else {
                return WriteResult(didWrite: false)
            }
            pasteboard.clearContents()
            let wrote = pasteboard.writeObjects(fileURLs)
            return WriteResult(didWrite: wrote)
        }
    }
}
