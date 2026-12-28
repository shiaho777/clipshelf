import Foundation

extension ClipboardManager {
    func storeCapture(_ content: CapturedContent, isSensitive: Bool, expiresAt: Date?, autoPin: Bool) {
        let bundleID = content.sourceBundleID
        let name = content.sourceAppName
        switch content.kind {
        case .text(let text):
            addTextItem(
                content: text, sourceBundleID: bundleID, sourceAppName: name,
                isSensitive: isSensitive, expiresAt: expiresAt, autoPin: autoPin
            )
        case .richText(let text, let data):
            addRichTextItem(
                content: text, rtfData: data, sourceBundleID: bundleID, sourceAppName: name,
                isSensitive: isSensitive, expiresAt: expiresAt, autoPin: autoPin
            )
        case .image(let data):
            prepareAndAddImageItem(
                imageData: data, sourceBundleID: bundleID, sourceAppName: name,
                isScreenshot: content.isScreenshot, isSensitive: isSensitive, expiresAt: expiresAt, autoPin: autoPin
            )
        case .imageFile(let data, let ext):
            prepareAndAddImageItem(
                imageData: data, sourceBundleID: bundleID, sourceAppName: name, fileExtension: ext,
                isScreenshot: content.isScreenshot, isSensitive: isSensitive, expiresAt: expiresAt, autoPin: autoPin
            )
        case .fileURL(let paths):
            addFileURLItem(
                paths: paths, sourceBundleID: bundleID, sourceAppName: name,
                isSensitive: isSensitive, expiresAt: expiresAt, autoPin: autoPin, isScreenshot: content.isScreenshot
            )
        }
    }
}
