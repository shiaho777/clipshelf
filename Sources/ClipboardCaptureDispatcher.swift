import Foundation

@MainActor
final class ClipboardCaptureDispatcher {
    private let addText: (String, String?, String?, Bool, Date?, Bool) -> ClipboardItem
    private let addRichText: (String, Data, String?, String?, Bool, Date?, Bool) -> ClipboardItem
    private let addImage: (Data, String?, String?, String?, Bool, Date?, Bool, Bool, ((ClipboardItem) -> Void)?) -> Void
    private let addFileURL: ([String], String?, String?, Bool, Date?, Bool, Bool) -> ClipboardItem

    init(
        addText: @escaping (String, String?, String?, Bool, Date?, Bool) -> ClipboardItem,
        addRichText: @escaping (String, Data, String?, String?, Bool, Date?, Bool) -> ClipboardItem,
        addImage: @escaping (Data, String?, String?, String?, Bool, Date?, Bool, Bool, ((ClipboardItem) -> Void)?) -> Void,
        addFileURL: @escaping ([String], String?, String?, Bool, Date?, Bool, Bool) -> ClipboardItem
    ) {
        self.addText = addText
        self.addRichText = addRichText
        self.addImage = addImage
        self.addFileURL = addFileURL
    }

    convenience init(manager: ClipboardManager) {
        self.init(
            addText: { [weak manager] content, sourceBundleID, sourceAppName, isSensitive, expiresAt, autoPin in
                guard let manager else {
                    return ClipboardItem(content: content, type: .text)
                }
                return manager.addTextItem(
                    content: content,
                    sourceBundleID: sourceBundleID,
                    sourceAppName: sourceAppName,
                    isSensitive: isSensitive,
                    expiresAt: expiresAt,
                    autoPin: autoPin
                )
            },
            addRichText: { [weak manager] content, rtfData, sourceBundleID, sourceAppName, isSensitive, expiresAt, autoPin in
                guard let manager else {
                    return ClipboardItem(content: content, rtfData: rtfData, type: .richText)
                }
                return manager.addRichTextItem(
                    content: content,
                    rtfData: rtfData,
                    sourceBundleID: sourceBundleID,
                    sourceAppName: sourceAppName,
                    isSensitive: isSensitive,
                    expiresAt: expiresAt,
                    autoPin: autoPin
                )
            },
            addImage: { [weak manager] imageData, sourceBundleID, sourceAppName, fileExtension, isSensitive, expiresAt, autoPin, isScreenshot, completion in
                manager?.prepareAndAddImageItem(
                    imageData: imageData,
                    sourceBundleID: sourceBundleID,
                    sourceAppName: sourceAppName,
                    fileExtension: fileExtension,
                    isScreenshot: isScreenshot,
                    isSensitive: isSensitive,
                    expiresAt: expiresAt,
                    autoPin: autoPin,
                    completion: completion
                )
            },
            addFileURL: { [weak manager] paths, sourceBundleID, sourceAppName, isSensitive, expiresAt, autoPin, isScreenshot in
                guard let manager else {
                    return ClipboardItem(content: "", type: .fileURL)
                }
                return manager.addFileURLItem(
                    paths: paths,
                    sourceBundleID: sourceBundleID,
                    sourceAppName: sourceAppName,
                    isSensitive: isSensitive,
                    expiresAt: expiresAt,
                    autoPin: autoPin,
                    isScreenshot: isScreenshot
                )
            }
        )
    }

    func dispatch(
        _ content: CapturedContent,
        isSensitive: Bool = false,
        expiresAt: Date? = nil,
        autoPin: Bool = false
    ) {
        let shouldEnqueue = PasteQueue.shared.stackMode && !isSensitive

        switch content.kind {
        case .text(let text):
            let item = addText(
                text,
                content.sourceBundleID,
                content.sourceAppName,
                isSensitive,
                expiresAt,
                autoPin
            )
            if shouldEnqueue { PasteQueue.shared.enqueue(item) }
        case .richText(let text, let rtfData):
            let item = addRichText(
                text,
                rtfData,
                content.sourceBundleID,
                content.sourceAppName,
                isSensitive,
                expiresAt,
                autoPin
            )
            if shouldEnqueue { PasteQueue.shared.enqueue(item) }
        case .image(let data):
            addImage(
                data,
                content.sourceBundleID,
                content.sourceAppName,
                nil,
                isSensitive,
                expiresAt,
                autoPin,
                content.isScreenshot
            ) { [shouldEnqueue] item in
                if shouldEnqueue { PasteQueue.shared.enqueue(item) }
            }
        case .imageFile(let data, let fileExtension):
            addImage(
                data,
                content.sourceBundleID,
                content.sourceAppName,
                fileExtension,
                isSensitive,
                expiresAt,
                autoPin,
                content.isScreenshot
            ) { [shouldEnqueue] item in
                if shouldEnqueue { PasteQueue.shared.enqueue(item) }
            }
        case .fileURL(let paths):
            let item = addFileURL(
                paths,
                content.sourceBundleID,
                content.sourceAppName,
                isSensitive,
                expiresAt,
                autoPin,
                content.isScreenshot
            )
            if shouldEnqueue { PasteQueue.shared.enqueue(item) }
        }
    }
}
