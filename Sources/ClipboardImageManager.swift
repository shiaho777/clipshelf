import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import os

struct PreparedClipboardImage {
    let hash: String
    let fileName: String?
    let inlineData: Data?
    let saveError: String?
}

struct ClipboardImagePasteboardPayload {
    let type: NSPasteboard.PasteboardType
    let data: Data?
    let dataProvider: NSPasteboardItemDataProvider?
}

final class ClipboardImagePasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
    private let fileName: String
    private let fileURL: URL

    init(fileName: String, fileURL: URL) {
        self.fileName = fileName
        self.fileURL = fileURL
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard let data = ImageCache.shared.data(for: fileName, loader: {
            try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
        }) else { return }
        item.setData(data, forType: type)
    }
}

enum ClipboardImageStoragePreparation {
    static let compressionThreshold = 2 * 1024 * 1024

    static func storedRepresentation(of data: Data, fileExtension: String?) -> (Data, String) {
        if let ext = normalizedImageExtension(fileExtension) {
            return (data, ext)
        }
        var workingData = data
        if fileExtension?.lowercased() == "tiff" || fileExtension?.lowercased() == "tif" {
            if let png = pngRepresentation(of: data) {
                workingData = png
            } else {
                return (data, "tiff")
            }
        }
        guard workingData.count > compressionThreshold,
              let source = CGImageSourceCreateWithData(workingData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (workingData, "png")
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData, "public.jpeg" as CFString, 1, nil
        ) else { return (workingData, "png") }
        CGImageDestinationAddImage(
            dest, cgImage,
            [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        )
        guard CGImageDestinationFinalize(dest) else { return (workingData, "png") }
        let jpegData = mutableData as Data
        guard jpegData.count < workingData.count else { return (workingData, "png") }
        return (jpegData, "jpg")
    }

    static func pngRepresentation(of data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData, "public.png" as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return Data(referencing: mutableData)
    }

    static func normalizedImageExtension(_ fileExtension: String?) -> String? {
        guard let fileExtension else { return nil }
        switch fileExtension.lowercased() {
        case "png", "jpg", "jpeg", "heic", "heif":
            return fileExtension.lowercased() == "jpeg" ? "jpg" : fileExtension.lowercased()
        default:
            return nil
        }
    }
}

@MainActor
final class ClipboardImageManager {
    let imageStore: ClipboardImageStore
    private let ocrService: OCRServiceProtocol
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "ImageManager")

    init(imageStore: ClipboardImageStore, ocrService: OCRServiceProtocol) {
        self.imageStore = imageStore
        self.ocrService = ocrService
    }

    func resolvedImage(for item: ClipboardItem) -> NSImage? {
        guard item.type == .image else { return nil }
        if let data = item.imageData {
            return ImageCache.shared.image(for: item.id, data: data, fileName: item.imageFileName)
        }
        guard let fileName = item.imageFileName else { return nil }
        return ImageCache.shared.image(for: item.id, fileName: fileName) {
            imageStore.imageData(for: fileName)
        }
    }

    func imageData(for item: ClipboardItem) -> Data? {
        if let inlineData = item.imageData { return inlineData }
        guard let fileName = item.imageFileName else { return nil }
        return ImageCache.shared.data(for: fileName) { [imageStore] in
            imageStore.imageData(for: fileName)
        }
    }

    func ocrInput(for item: ClipboardItem) -> OCRInput? {
        if let data = item.imageData { return .data(data) }
        guard let name = item.imageFileName else { return nil }
        if imageStore is FileClipboardImageStore {
            guard OCRMessage.isValidFileName(name) else { return nil }
            return .file(imageStore.fileURL(for: name))
        }
        return imageData(for: item).map(OCRInput.data)
    }

    func imageFileURL(for item: ClipboardItem) -> URL? {
        guard let fileName = item.imageFileName else { return nil }
        return imageStore.fileURL(for: fileName)
    }

    func pasteboardPayload(for item: ClipboardItem) -> ClipboardImagePasteboardPayload? {
        guard item.type == .image else { return nil }
        let type = pasteboardType(for: item)
        if let inlineData = item.imageData {
            return ClipboardImagePasteboardPayload(type: type, data: inlineData, dataProvider: nil)
        }
        guard let fileName = item.imageFileName else { return nil }
        if imageStore is FileClipboardImageStore {
            let provider = ClipboardImagePasteboardDataProvider(fileName: fileName, fileURL: imageStore.fileURL(for: fileName))
            return ClipboardImagePasteboardPayload(type: type, data: nil, dataProvider: provider)
        }
        guard let data = imageData(for: item) else { return nil }
        return ClipboardImagePasteboardPayload(type: type, data: data, dataProvider: nil)
    }

    private func pasteboardType(for item: ClipboardItem) -> NSPasteboard.PasteboardType {
        let ext = item.imageFileName.flatMap { URL(fileURLWithPath: $0).pathExtension.lowercased() }
        if let ext, let type = UTType(filenameExtension: ext), type.conforms(to: .image) {
            return NSPasteboard.PasteboardType(type.identifier)
        }
        return .png
    }

    func thumbnail(for item: ClipboardItem, maxPixelSize: Int = 160) -> NSImage? {
        if let fileName = item.imageFileName {
            return ImageCache.shared.thumbnail(for: fileName, maxPixelSize: maxPixelSize) { [imageStore] in
                imageStore.imageData(for: fileName)
            }
        }
        guard let data = item.imageData else { return nil }
        return ImageCache.shared.thumbnail(for: item.id.uuidString, maxPixelSize: maxPixelSize) {
            data
        }
    }

    func saveImageFile(_ data: Data, fileExtension: String? = nil) -> (fileName: String?, inlineData: Data?) {
        let (finalData, ext) = ClipboardImageStoragePreparation.storedRepresentation(of: data, fileExtension: fileExtension)
        let fileName = "\(UUID().uuidString).\(ext)"
        do {
            try imageStore.saveImageData(finalData, fileName: fileName)
            return (fileName, nil)
        } catch {
            logger.error("Failed to save image file: \(error.localizedDescription)")
            return (nil, data)
        }
    }

    func prepareImageFile(_ data: Data, fileExtension: String? = nil, preserveOriginal: Bool = false) async -> PreparedClipboardImage {
        let imageStore = imageStore
        let prepared = await Task.detached(priority: .userInitiated) {
            let hash = ClipboardItem.hash(for: data)
            let (finalData, ext): (Data, String)
            if preserveOriginal, let fileExtension, let type = UTType(filenameExtension: fileExtension),
               type.conforms(to: .image), let canonical = type.preferredFilenameExtension {
                (finalData, ext) = (data, canonical)
            } else {
                (finalData, ext) = ClipboardImageStoragePreparation.storedRepresentation(of: data, fileExtension: fileExtension)
            }
            let fileName = "\(UUID().uuidString).\(ext)"
            do {
                try imageStore.saveImageData(finalData, fileName: fileName)
                return PreparedClipboardImage(hash: hash, fileName: fileName, inlineData: nil, saveError: nil)
            } catch {
                return PreparedClipboardImage(hash: hash, fileName: nil, inlineData: data, saveError: error.localizedDescription)
            }
        }.value
        if let saveError = prepared.saveError {
            logger.error("Failed to save image file: \(saveError)")
        }
        return prepared
    }

    func removeImages(
        for removed: [ClipboardItem], keeping retained: [ClipboardItem],
        history: ClipboardHistoryStore, background: Bool = false
    ) {
        let images = removed.filter { $0.type == .image }
        guard !images.isEmpty else { return }
        let ids = Set(images.map(\.id))
        let names = Set(retained.lazy.compactMap(\.imageFileName))
        let log = logger
        let store = imageStore
        let cleanup: @Sendable () -> Void = {
            guard let stored = try? history.allImageFileNames(excludingIDs: ids) else {
                log.error("Could not enumerate image references; skipping image file deletion")
                return
            }
            let unreferenced = Set(images.compactMap(\.imageFileName)).subtracting(names).subtracting(stored)
            for fileName in unreferenced { store.deleteImageFile(named: fileName) }
            for item in images {
                ImageCache.shared.remove(
                    item.id, fileName: item.imageFileName,
                    removeSharedImage: item.imageFileName.map(unreferenced.contains) ?? false
                )
            }
        }
        if background {
            Task.detached(priority: .utility, operation: cleanup)
        } else {
            cleanup()
        }
    }

    func pruneImages(keeping retained: [ClipboardItem], history: ClipboardHistoryStore) {
        let names = Set(retained.lazy.compactMap(\.imageFileName))
        let store = imageStore
        Task.detached(priority: .utility) {
            guard let stored = try? history.allImageFileNames(excludingIDs: []) else { return }
            store.pruneOrphanedFiles(referencedFileNames: stored.union(names))
        }
    }

    func recognizeText(in input: OCRInput, completion: @escaping (String?) -> Void) {
        ocrService.recognizeText(in: input, completion: completion)
    }

    func recognizeText(in imageData: Data) async -> String? {
        await ocrService.recognizeText(in: imageData)
    }

    @discardableResult
    func migrateLegacyInlineImages(items: inout [ClipboardItem]) -> Bool {
        var migrated = false
        for i in items.indices where items[i].type == .image && items[i].imageData != nil && items[i].imageFileName == nil {
            guard let data = items[i].imageData else { continue }
            let fileName = "\(items[i].id.uuidString).png"
            let fileURL = imageStore.fileURL(for: fileName)
            do {
                if !FileManager.default.fileExists(atPath: fileURL.path) {
                    try imageStore.saveImageData(data, fileName: fileName)
                }
                items[i].imageFileName = fileName
                if items[i].imageHash == nil { items[i].imageHash = ClipboardItem.hash(for: data) }
                items[i].imageData = nil
                migrated = true
            } catch {
                logger.error("Failed to migrate legacy image \(fileName): \(error.localizedDescription)")
            }
        }
        return migrated
    }
}
