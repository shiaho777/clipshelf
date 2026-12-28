import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ManualHistoryError: String, Error {
    case full = "history.add.full"
    case empty = "history.add.empty"
    case invalidImage = "history.add.invalidImage"
    case tooLarge = "history.add.tooLarge"
    case discarded = "history.add.discarded"
    case saveFailed = "history.add.saveFailed"
}

enum ManualHistoryInput {
    case text(String)
    case image(ManualHistoryImage)

    static func hasContent(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    func kind() throws -> CapturedContent.Kind {
        switch self {
        case .text(let text):
            guard Self.hasContent(text) else { throw ManualHistoryError.empty }
            return .text(content: text)
        case .image(let image):
            return .imageFile(data: image.data, fileExtension: image.fileExtension)
        }
    }
}

struct ManualHistoryImage {
    static let types: [UTType] = [.png, .jpeg, .heic, .heif, .gif, .webP, .tiff, .bmp]

    enum Source {
        case file(URL)
        case bytes(Data)

        @MainActor
        static func pasted(from board: NSPasteboard) throws -> Source {
            if board.availableType(from: [.fileURL]) != nil, let url = NSURL(from: board) as URL?, url.isFileURL {
                return .file(url)
            }
            for type in ManualHistoryImage.types {
                if let data = board.data(forType: .init(type.identifier)) {
                    return .bytes(data)
                }
            }
            throw ManualHistoryError.invalidImage
        }

        func read() throws -> Data {
            switch self {
            case .bytes(let data):
                return data
            case .file(let url):
                guard url.isFileURL else { throw ManualHistoryError.invalidImage }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true else { throw ManualHistoryError.invalidImage }
                guard let size = info.fileSize, size <= ClipboardMonitor.maxImageBytes else {
                    throw ManualHistoryError.tooLarge
                }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }
        }
    }

    let data: Data
    let fileExtension: String
    let preview: CGImage
    let width: Int
    let height: Int

    init(source: Source) throws {
        let bytes = try source.read()
        guard bytes.count <= ClipboardMonitor.maxImageBytes else { throw ManualHistoryError.tooLarge }
        try Task.checkCancellation()
        guard let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(image) as String?,
              let type = UTType(identifier), Self.types.contains(type),
              let ext = type.preferredFilenameExtension,
              CGImageSourceGetStatus(image) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int, w > 0,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, h > 0,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 680,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ManualHistoryError.invalidImage }
        let rotated = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        width = rotated ? h : w
        height = rotated ? w : h
        fileExtension = ext
        data = bytes
        preview = thumbnail
    }
}
