import Foundation
import AppKit
import ImageIO
import CryptoKit
import Compression
import zlib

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
        var bitmap: CGImage?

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

    func loadPanelThumbnail(at url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            loadPanelThumbnail(for: url.lastPathComponent) {
                guard !Task.isCancelled else { return nil }
                return try? Data(contentsOf: url, options: [.mappedIfSafe])
            }
        }
    }

    func loadPanelThumbnail(for fileName: String, dataLoader: () -> Data?) -> CGImage? {
        loadThumbnail(for: fileName, maxPixelSize: Self.panelThumbnailSize, panel: true, dataLoader: dataLoader)?.bitmap
    }

    func thumbnailData(for fileName: String, maxPixelSize: Int, dataLoader: () -> Data?) -> Data? {
        let key = "\(fileName)#thumb#\(maxPixelSize)" as NSString
        if let cached = thumbnailDataCache.object(forKey: key) { return Data(referencing: cached) }
        return loadThumbnail(for: fileName, maxPixelSize: maxPixelSize, panel: false, dataLoader: dataLoader)?.data
    }

    private func loadThumbnail(for fileName: String, maxPixelSize: Int, panel: Bool, retry: Bool = true, dataLoader: () -> Data?) -> ThumbnailLoad? {
        let token = "\(fileName)#thumb#\(maxPixelSize)"
        let cacheKey = token as NSString
        if panel, thumbnailCache.object(forKey: cacheKey) != nil { return nil }
        let key = panel ? token + "#panel" : token
        let (load, owner, generation) = lock.withLock {
            if let pending = thumbnailLoads[key] { return (pending, false, thumbnailGeneration) }
            let load = ThumbnailLoad()
            thumbnailLoads[key] = load
            return (load, true, thumbnailGeneration)
        }
        guard owner else {
            load.done.wait()
            guard !Task.isCancelled else { return nil }
            if load.bitmap != nil || load.data != nil { return load }
            guard retry, lock.withLock({ generation == thumbnailGeneration }) else { return nil }
            return loadThumbnail(for: fileName, maxPixelSize: maxPixelSize, panel: panel, retry: false, dataLoader: dataLoader)
        }
        defer {
            lock.withLock { if thumbnailLoads[key] === load { thumbnailLoads[key] = nil } }
            load.done.leave()
        }
        guard !Task.isCancelled else { return nil }
        if panel, thumbnailCache.object(forKey: cacheKey) != nil { return nil }
        if !panel, let data = thumbnailDataCache.object(forKey: cacheKey) {
            load.data = Data(referencing: data)
            return load
        }
        let url = thumbnailDiskFileURL(fileName: fileName, maxPixelSize: maxPixelSize)
        let rasterURL = maxPixelSize == Self.panelThumbnailSize ? url?.deletingPathExtension().appendingPathExtension("lz4") : nil
        let bitmap: CGImage
        var writeURL: URL?
        var obsoleteURL: URL?
        var encoded: Data?
        if let rasterURL, let bytes = try? Data(contentsOf: rasterURL), let image = PanelRaster.decode(bytes) {
            bitmap = image
            if !panel { encoded = pngData(image) }
        } else {
            let disk = url.flatMap { try? Data(contentsOf: $0) }
            let hit = disk.flatMap { decodedThumbnail($0, maxPixelSize: maxPixelSize) }
            guard let image = hit ?? dataLoader().flatMap({ decodedThumbnail($0, maxPixelSize: maxPixelSize) }) else { return nil }
            bitmap = image
            if panel, let rasterURL, let bytes = PanelRaster.encode(image) {
                encoded = bytes
                writeURL = rasterURL
                if disk != nil { obsoleteURL = url }
            } else if hit != nil {
                encoded = disk
            } else if !panel || url != nil {
                encoded = pngData(image)
                writeURL = url
            }
        }
        let image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
        load.bitmap = bitmap
        if !panel { load.data = encoded }
        let accepted = lock.withLock {
            guard thumbnailGeneration == generation else { return false }
            thumbnailSizes.insert(maxPixelSize)
            if let data = load.data { thumbnailDataCache.setObject(data as NSData, forKey: cacheKey, cost: data.count) }
            thumbnailCache.setObject(image, forKey: cacheKey, cost: bitmap.bytesPerRow * bitmap.height)
            return true
        }
        if accepted, let writeURL, let encoded {
            publish(encoded, to: writeURL, replacing: obsoleteURL, generation: generation)
        }
        return load
    }

    private func publish(_ data: Data, to url: URL, replacing obsolete: URL?, generation: UInt64) {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temporary)
            lock.withLock {
                guard thumbnailGeneration == generation,
                      rename(temporary.path, url.path) == 0 else {
                    unlink(temporary.path)
                    return
                }
                if let obsolete { unlink(obsolete.path) }
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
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

    private func pngData(_ cgImage: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    func cachedThumbnail(for fileName: String, maxPixelSize: Int) -> NSImage? {
        let cacheKey = "\(fileName)#thumb#\(maxPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        guard let data = thumbnailDataCache.object(forKey: cacheKey) else { return nil }
        return thumbnail(for: fileName, maxPixelSize: maxPixelSize) { Data(referencing: data) }
    }
    
    private func thumbnailDiskFileURL(fileName: String, maxPixelSize: Int) -> URL? {
        guard let root = lock.withLock({ thumbnailDiskCacheDirectory }) else {
            return nil
        }
        let directory = root.appendingPathComponent(Self.diskKey(for: fileName), isDirectory: true)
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

enum PanelRaster {
    private static let limit = 64 * 1024
    private static let headerSize = 5
    private static let checksumSize = MemoryLayout<UInt32>.size
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let formats: [CGImageAlphaInfo] = [.noneSkipLast, .premultipliedLast, .premultipliedFirst, .noneSkipFirst]

    static func encode(_ image: CGImage) -> Data? {
        guard image.width <= ImageCache.panelThumbnailSize, image.height <= ImageCache.panelThumbnailSize,
              image.bitsPerPixel == 32, image.bitsPerComponent == 8, image.bytesPerRow == image.width * 4,
              image.colorSpace == rgb, image.decode == nil, image.renderingIntent == .defaultIntent,
              let format = formats.firstIndex(where: { $0.rawValue == image.bitmapInfo.rawValue }),
              let pixels = image.dataProvider?.data, let source = CFDataGetBytePtr(pixels) else { return nil }
        let count = image.bytesPerRow * image.height
        guard CFDataGetLength(pixels) >= count else { return nil }
        let capacity = min(limit, count)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { output in
            let length = compression_encode_buffer(output.baseAddress!, capacity, source, count, nil, COMPRESSION_LZ4)
            guard length > 0 else { return nil }
            var result = Data([1, UInt8(image.width), UInt8(image.height), UInt8(format), image.shouldInterpolate ? 1 : 0])
            result.append(output.baseAddress!, count: length)
            var checksum = result.withUnsafeBytes { raw in
                UInt32(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count))).littleEndian
            }
            withUnsafeBytes(of: &checksum) { result.append(contentsOf: $0) }
            return result
        }
    }

    static func decode(_ data: Data) -> CGImage? {
        data.withUnsafeBytes { raw -> CGImage? in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.count - checksumSize
            guard end > headerSize, end <= headerSize + limit, bytes[0] == 1, bytes[4] <= 1,
                  UInt32(crc32(0, bytes.baseAddress, uInt(end))) == UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: end, as: UInt32.self)) else { return nil }
            let width = Int(bytes[1]), height = Int(bytes[2]), index = Int(bytes[3])
            guard width > 0, height > 0, max(width, height) <= ImageCache.panelThumbnailSize,
                  formats.indices.contains(index) else { return nil }
            let count = width * height * 4
            guard let pixels = mmap(nil, count + 1, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                  pixels != MAP_FAILED else { return nil }
            let written = compression_decode_buffer(
                pixels.assumingMemoryBound(to: UInt8.self), count + 1,
                bytes.baseAddress! + headerSize, end - headerSize, nil, COMPRESSION_LZ4
            )
            guard written == count, let provider = CGDataProvider(dataInfo: nil, data: pixels, size: count, releaseData: { _, address, size in
                munmap(UnsafeMutableRawPointer(mutating: address), size + 1)
            }) else {
                munmap(pixels, count + 1)
                return nil
            }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                           space: rgb, bitmapInfo: CGBitmapInfo(rawValue: formats[index].rawValue),
                           provider: provider, decode: nil, shouldInterpolate: bytes[4] == 1, intent: .defaultIntent)
        }
    }
}
