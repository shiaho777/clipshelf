import Foundation
import AppKit
import ImageIO
import CryptoKit

class ImageCache {
    static let shared = ImageCache()
    private let itemCache = NSCache<NSString, NSImage>()
    private let sharedFileCache = NSCache<NSString, NSImage>()
    private let thumbnailCache = NSCache<NSString, NSImage>()
    private let thumbnailDataCache = NSCache<NSString, NSData>()
    private let sharedDataCache = NSCache<NSString, NSData>()
    private let lock = NSLock()
    private var thumbnailSizes: Set<Int> = []
    private var thumbnailGeneration: UInt64 = 0
    private var thumbnailLoads: [String: ThumbnailLoad] = [:]

    private final class ThumbnailLoad {
        let done = DispatchGroup()
        var data: Data?

        init() { done.enter() }
    }
    private var thumbnailDiskCacheDirectory: URL?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    
    static func memoryScaleFactor(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Double {
        let gigabytes = Double(physicalMemory) / 1_073_741_824
        if gigabytes < 8 { return 0.25 }
        if gigabytes < 16 { return 0.5 }
        return 1.0
    }

    init() {
        let scale = Self.memoryScaleFactor()
        func scaled(_ bytes: Int) -> Int { Int(Double(bytes) * scale) }
        itemCache.countLimit = 8
        itemCache.totalCostLimit = scaled(2 * 1024 * 1024)
        sharedFileCache.countLimit = 8
        sharedFileCache.totalCostLimit = scaled(4 * 1024 * 1024)
        thumbnailCache.countLimit = 16
        thumbnailCache.totalCostLimit = scaled(1024 * 1024)
        thumbnailDataCache.countLimit = 64
        thumbnailDataCache.totalCostLimit = scaled(2 * 1024 * 1024)
        sharedDataCache.countLimit = 8
        sharedDataCache.totalCostLimit = scaled(2 * 1024 * 1024)

        memoryPressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        memoryPressureSource?.setEventHandler { [weak self] in
            self?.clearAll()
        }
        memoryPressureSource?.resume()
    }
    
    deinit {
        memoryPressureSource?.cancel()
    }
    
    func clearAll() {
        itemCache.removeAllObjects()
        sharedFileCache.removeAllObjects()
        sharedDataCache.removeAllObjects()
        lock.withLock {
            thumbnailGeneration &+= 1
            thumbnailSizes.removeAll()
            thumbnailLoads.removeAll()
            thumbnailCache.removeAllObjects()
            thumbnailDataCache.removeAllObjects()
        }
    }

    func configureThumbnailDiskCache(directory: URL?) {
        lock.withLock {
            thumbnailDiskCacheDirectory = directory
        }
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
    
    private func cacheImage(_ image: NSImage, bytes: Int, key: NSString, in cache: NSCache<NSString, NSImage>) {
        var cost = bytes
        for rep in image.representations {
            let width = max(1, rep.pixelsWide)
            let height = max(1, rep.pixelsHigh)
            guard width <= (cache.totalCostLimit - cost) / 4 / height else { return }
            cost += width * height * 4
        }
        if cost <= cache.totalCostLimit {
            cache.setObject(image, forKey: key, cost: cost)
        }
    }

    func image(for id: UUID, data: Data?, fileName: String? = nil) -> NSImage? {
        let cache = fileName == nil ? itemCache : sharedFileCache
        let key = (fileName ?? id.uuidString) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let data, let image = NSImage(data: data) else { return nil }
        cacheImage(image, bytes: data.count, key: key, in: cache)
        return image
    }

    func image(for id: UUID, fileName: String, dataLoader: () -> Data?) -> NSImage? {
        if let cached = cachedSharedImage(for: fileName) { return cached }
        return image(for: id, data: dataLoader(), fileName: fileName)
    }

    func cachedSharedImage(for fileName: String) -> NSImage? {
        sharedFileCache.object(forKey: fileName as NSString)
    }

    func thumbnail(for fileName: String, maxPixelSize: Int, dataLoader: () -> Data?) -> NSImage? {
        let cacheKey = "\(fileName)#thumb#\(maxPixelSize)" as NSString
        let generation = lock.withLock { thumbnailGeneration }
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        guard let data = dataLoader(), let cgImage = decodedThumbnail(data, maxPixelSize: maxPixelSize) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        lock.withLock {
            guard generation == thumbnailGeneration else { return }
            thumbnailSizes.insert(maxPixelSize)
            thumbnailCache.setObject(image, forKey: cacheKey, cost: cgImage.bytesPerRow * cgImage.height)
        }
        return image
    }

    static let panelThumbnailSize = 160

    func cachedPanelThumbnail(for fileName: String) -> NSImage? {
        thumbnailCache.object(forKey: "\(fileName)#thumb#\(Self.panelThumbnailSize)" as NSString)
    }

    func loadPanelThumbnail(at url: URL) -> Data? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            loadPanelThumbnail(for: url.lastPathComponent) {
                guard !Task.isCancelled else { return nil }
                return try? Data(contentsOf: url, options: [.mappedIfSafe])
            }
        }
    }

    func loadPanelThumbnail(for fileName: String, dataLoader: () -> Data?) -> Data? {
        thumbnailData(for: fileName, maxPixelSize: Self.panelThumbnailSize, retainData: false, dataLoader: dataLoader)
    }

    func thumbnailData(for fileName: String, maxPixelSize: Int, retainData: Bool = true, dataLoader: () -> Data?) -> Data? {
        let key = "\(fileName)#thumb#\(maxPixelSize)"
        let cacheKey = key as NSString
        if let cached = thumbnailDataCache.object(forKey: cacheKey) {
            return Data(referencing: cached)
        }
        if !retainData, thumbnailCache.object(forKey: cacheKey) != nil { return nil }
        let (load, owner, generation) = lock.withLock {
            if let pending = thumbnailLoads[key] { return (pending, false, thumbnailGeneration) }
            let load = ThumbnailLoad()
            thumbnailLoads[key] = load
            return (load, true, thumbnailGeneration)
        }
        guard owner else {
            load.done.wait()
            guard !Task.isCancelled else { return nil }
            return load.data ?? makeThumbnailData(maxPixelSize: maxPixelSize, dataLoader: dataLoader)?.data
        }
        defer {
            lock.withLock { if thumbnailLoads[key] === load { thumbnailLoads[key] = nil } }
            load.done.leave()
        }
        guard !Task.isCancelled else { return nil }
        if !retainData, thumbnailCache.object(forKey: cacheKey) != nil { return nil }
        if let cached = thumbnailDataCache.object(forKey: cacheKey) {
            load.data = Data(referencing: cached)
            return load.data
        }
        let diskData = loadThumbnailDataFromDisk(fileName: fileName, maxPixelSize: maxPixelSize)
        let result: Data
        let bitmap: CGImage
        let shouldPersist: Bool
        if let diskData, let image = decodedThumbnail(diskData, maxPixelSize: maxPixelSize) {
            result = diskData
            bitmap = image
            shouldPersist = false
        } else if let thumbnail = makeThumbnailData(maxPixelSize: maxPixelSize, dataLoader: dataLoader) {
            (result, bitmap) = thumbnail
            shouldPersist = true
        } else {
            return nil
        }
        let image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
        load.data = result
        let shouldSave = lock.withLock {
            guard thumbnailGeneration == generation else { return false }
            thumbnailSizes.insert(maxPixelSize)
            if retainData { thumbnailDataCache.setObject(result as NSData, forKey: cacheKey, cost: result.count) }
            thumbnailCache.setObject(image, forKey: cacheKey, cost: bitmap.bytesPerRow * bitmap.height)
            return shouldPersist
        }
        if shouldSave { saveThumbnailDataToDisk(result, fileName: fileName, maxPixelSize: maxPixelSize) }
        return result
    }

    private func decodedThumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }

    private func makeThumbnailData(maxPixelSize: Int, dataLoader: () -> Data?) -> (data: Data, bitmap: CGImage)? {
        guard let data = dataLoader(), let cgImage = decodedThumbnail(data, maxPixelSize: maxPixelSize) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, cgImage)
    }

    func cachedThumbnail(for fileName: String, maxPixelSize: Int) -> NSImage? {
        let cacheKey = "\(fileName)#thumb#\(maxPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        guard let data = thumbnailDataCache.object(forKey: cacheKey) else { return nil }
        return thumbnail(for: fileName, maxPixelSize: maxPixelSize) { Data(referencing: data) }
    }
    
    private func loadThumbnailDataFromDisk(fileName: String, maxPixelSize: Int) -> Data? {
        guard let url = thumbnailDiskFileURL(fileName: fileName, maxPixelSize: maxPixelSize, createDirectory: false) else {
            return nil
        }
        return try? Data(contentsOf: url, options: [.mappedIfSafe])
    }

    private func saveThumbnailDataToDisk(_ data: Data, fileName: String, maxPixelSize: Int) {
        guard let url = thumbnailDiskFileURL(fileName: fileName, maxPixelSize: maxPixelSize, createDirectory: true) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    private func thumbnailDiskFileURL(fileName: String, maxPixelSize: Int, createDirectory: Bool) -> URL? {
        guard let root = lock.withLock({ thumbnailDiskCacheDirectory }) else {
            return nil
        }
        let directory = root.appendingPathComponent(Self.diskKey(for: fileName), isDirectory: true)
        if createDirectory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appendingPathComponent("\(maxPixelSize).png")
    }

    private static func diskKey(for value: String) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func data(for fileName: String, loader: () -> Data?) -> Data? {
        let key = fileName as NSString
        if let cached = sharedDataCache.object(forKey: key) {
            return Data(referencing: cached)
        }
        guard let loaded = loader() else { return nil }
        if loaded.count <= sharedDataCache.totalCostLimit / 2 {
            sharedDataCache.setObject(loaded as NSData, forKey: key, cost: loaded.count)
        }
        return loaded
    }
    
    func remove(_ id: UUID, fileName: String? = nil, removeSharedImage: Bool = false) {
        itemCache.removeObject(forKey: id.uuidString as NSString)
        guard removeSharedImage, let fileName else { return }
        removeShared(fileName: fileName)
    }
    
    func removeShared(fileName: String) {
        let key = fileName as NSString
        sharedFileCache.removeObject(forKey: key)
        sharedDataCache.removeObject(forKey: key)
        lock.withLock {
            thumbnailGeneration &+= 1
            thumbnailLoads = thumbnailLoads.filter { !$0.key.hasPrefix(fileName + "#thumb#") }
            for size in thumbnailSizes {
                let key = "\(fileName)#thumb#\(size)" as NSString
                thumbnailCache.removeObject(forKey: key)
                thumbnailDataCache.removeObject(forKey: key)
            }
        }
        if let root = lock.withLock({ thumbnailDiskCacheDirectory }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(Self.diskKey(for: fileName), isDirectory: true))
        }
    }
}
