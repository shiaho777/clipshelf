import Foundation
import AppKit

enum ClipboardPasteboardWriter {
    struct WriteResult {
        let smartPasteDescription: String?
        let retainedProviders: [NSPasteboardItemDataProvider]
        let didWrite: Bool
    }

    static func write(
        item: ClipboardItem,
        to pasteboard: NSPasteboard,
        autoPaste: Bool,
        asPlainText: Bool,
        smartPasteEnabled: Bool,
        targetBundleID: String?,
        imagePayload: (() -> ClipboardImagePasteboardPayload?)?
    ) -> WriteResult {
        var retainedProviders: [NSPasteboardItemDataProvider] = []
        var smartPasteDescription: String?

        if autoPaste, !asPlainText, smartPasteEnabled, item.type == .text || item.type == .richText,
           let bundleID = targetBundleID,
           let payload = PasteAdapterManager.shared.adaptedPayload(
            for: bundleID,
            content: item.content,
            type: item.type
           ) {
            var wrote = false
            if payload.string != nil || payload.rtf != nil || payload.html != nil {
                pasteboard.clearContents()
                if let string = payload.string { wrote = pasteboard.setString(string, forType: .string) || wrote }
                if let rtf = payload.rtf { wrote = pasteboard.setData(rtf, forType: .rtf) || wrote }
                if let html = payload.html { wrote = pasteboard.setData(html, forType: .html) || wrote }
            }
            smartPasteDescription = PasteAdapterManager.shared.adapterName(for: bundleID)
            return WriteResult(
                smartPasteDescription: smartPasteDescription,
                retainedProviders: retainedProviders,
                didWrite: wrote
            )
        }

        if asPlainText, item.type != .image {
            pasteboard.clearContents()
            let text = item.type == .fileURL ? item.filePaths.joined(separator: "\n") : item.content
            let wrote = pasteboard.setString(text, forType: .string)
            return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: wrote)
        }

        switch item.type {
        case .image:
            guard let payload = imagePayload?() else {
                return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
            }
            if let provider = payload.dataProvider {
                let pasteboardItem = NSPasteboardItem()
                guard pasteboardItem.setDataProvider(provider, forTypes: [payload.type]) else {
                    return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
                }
                retainedProviders.append(provider)
                pasteboard.clearContents()
                let wrote = pasteboard.writeObjects([pasteboardItem]) && pasteboard.types?.contains(payload.type) == true
                guard wrote else {
                    return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
                }
            } else if let data = payload.data {
                pasteboard.clearContents()
                guard pasteboard.setData(data, forType: payload.type) else {
                    return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
                }
            } else {
                return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
            }
        case .richText, .text:
            pasteboard.clearContents()
            var wrote = false
            if item.type == .richText, let rtfData = item.rtfData {
                wrote = pasteboard.setData(rtfData, forType: .rtf)
            }
            wrote = pasteboard.setString(item.content, forType: .string) || wrote
            return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: wrote)
        case .fileURL:
            let fileURLs = item.filePaths.compactMap { URL(fileURLWithPath: $0) as NSURL }
            guard !fileURLs.isEmpty else {
                return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: false)
            }
            pasteboard.clearContents()
            let wrote = pasteboard.writeObjects(fileURLs)
            return WriteResult(smartPasteDescription: nil, retainedProviders: [], didWrite: wrote)
        }

        return WriteResult(
            smartPasteDescription: smartPasteDescription,
            retainedProviders: retainedProviders,
            didWrite: true
        )
    }
}
