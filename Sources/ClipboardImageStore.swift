import Foundation

protocol ClipboardImageStore: Sendable {
    func fileURL(for fileName: String) -> URL
    func imageData(for fileName: String) -> Data?
    func saveImageData(_ data: Data, fileName: String) throws
    func deleteImageFile(named fileName: String)
    func pruneOrphanedFiles(referencedFileNames: Set<String>)
}

final class FileClipboardImageStore: ClipboardImageStore, @unchecked Sendable {
    private let directoryURL: URL
    
    init(storageDirectory: URL) {
        directoryURL = storageDirectory.appendingPathComponent("images")
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        ImageCache.shared.configureThumbnailDiskCache(directory: directoryURL.appendingPathComponent("thumbnails", isDirectory: true))
    }
    
    func fileURL(for fileName: String) -> URL {
        directoryURL.appendingPathComponent(fileName)
    }
    
    func imageData(for fileName: String) -> Data? {
        let fileURL = fileURL(for: fileName)
        return try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
    }
    
    func saveImageData(_ data: Data, fileName: String) throws {
        let url = fileURL(for: fileName)
        let replacing = FileManager.default.fileExists(atPath: url.path)
        try data.write(to: url)
        if replacing { ImageCache.shared.removeShared(fileName: fileName) }
    }
    
    func deleteImageFile(named fileName: String) {
        try? FileManager.default.removeItem(at: fileURL(for: fileName))
        ImageCache.shared.removeShared(fileName: fileName)
    }
    
    func pruneOrphanedFiles(referencedFileNames: Set<String>) {
        guard let fileURLs = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        
        for fileURL in fileURLs where fileURL.lastPathComponent != "thumbnails" && !referencedFileNames.contains(fileURL.lastPathComponent) {
            try? FileManager.default.removeItem(at: fileURL)
            ImageCache.shared.removeShared(fileName: fileURL.lastPathComponent)
        }
    }
}
