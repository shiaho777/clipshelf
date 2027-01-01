import XCTest
import AppKit
@testable import ClipShelf

final class PerformanceBenchmarkTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeItems(count: Int) -> [ClipboardItem] {
        (0..<count).map { i in
            ClipboardItem(
                content: "item \(i) keyword benchmark text variant \(i % 100)",
                type: .text,
                sourceAppName: i.isMultiple(of: 2) ? "Safari" : "Notes"
            )
        }
    }

    private func populatedStore(count: Int) throws -> SQLiteHistoryStore {
        let dir = tempDir.appendingPathComponent("store-\(count)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = SQLiteHistoryStore(storageDirectory: dir)
        try store.saveItems(makeItems(count: count))
        return store
    }

    private func makeDataPortService() -> DataPortService {
        DataPortService(
            storageDirectory: tempDir,
            historyStore: InMemoryClipboardHistoryStore(),
            imageStore: InMemoryClipboardImageStore()
        )
    }

    private func makePNGData(width: Int, height: Int) -> Data {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        return image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .png, properties: [:]) ?? Data()
    }

    func testFTSSearchPerformance_1k() throws {
        let store = try populatedStore(count: 1_000)
        measure {
            _ = store.searchFTS("keyword")
        }
    }

    func testFTSSearchPerformance_10k() throws {
        let store = try populatedStore(count: 10_000)
        measure {
            _ = store.searchFTS("keyword")
        }
    }

    func testFTSSearchHonorsLimit() throws {
        let store = try populatedStore(count: 1_000)
        let results = store.searchFTS("keyword", limit: 200)
        XCTAssertEqual(results.count, 200)
    }

    func testFuzzySearchFallback_1k() {
        let items = makeItems(count: 1_000)
        measure {
            _ = FuzzySearch.search("keyword", in: items)
        }
    }

    func testFuzzySearchLimitPerformance_50k() {
        let items = makeItems(count: 50_000)
        measure {
            let results = FuzzySearch.search("keyword", in: items, limit: 200)
            XCTAssertLessThanOrEqual(results.count, 200)
        }
    }

    func testFuzzySearchPredicateLimitDoesNotMaterializeAllCandidates_50k() {
        let items = makeItems(count: 50_000)
        var predicateCalls = 0

        let results = FuzzySearch.search("", in: items, limit: 200) { item in
            predicateCalls += 1
            return item.type == .text
        }

        XCTAssertEqual(results.count, 200)
        XCTAssertEqual(predicateCalls, 200)
    }

    func testListPaginatorStopsAfterVisiblePage_50k() {
        let items = makeItems(count: 50_000)
        var evaluated = 0

        let page = ClipboardListPaginator.page(from: items, visibleCount: 200) { item in
            evaluated += 1
            return item.type == .text
        }

        XCTAssertEqual(page.items.count, 200)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(evaluated, 201)
    }

    @MainActor
    func testManagerAddTextDedupPerformance_50k() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        historyStore.seed(makeItems(count: 50_000))
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService()
        )

        measure {
            manager.addTextItem(content: "item 49999 keyword benchmark text variant 99")
        }
        XCTAssertLessThanOrEqual(manager.items.count, 2_001)
    }

    @MainActor
    func testManagerCopyUseCountPerformance_50k() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        historyStore.seed(makeItems(count: 50_000))
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService(),
            pasteboard: NSPasteboard(name: NSPasteboard.Name("com.test.PerfBench.\(UUID().uuidString)"))
        )
        let target = manager.items.last!

        measure {
            manager.copyToClipboard(target)
        }
        XCTAssertGreaterThan(manager.item(byID: target.id)?.useCount ?? 0, 0)
    }

    @MainActor
    func testManagerCopyAfterHeadInsertPerformance_50k() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        historyStore.seed(makeItems(count: 50_000))
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService(),
            pasteboard: NSPasteboard(name: NSPasteboard.Name("com.test.PerfBench.\(UUID().uuidString)"))
        )
        XCTAssertLessThanOrEqual(manager.items.count, 2_000)
        let target = manager.items[min(10, max(0, manager.items.count - 1))]
        manager.addTextItem(content: "fresh head insert")

        measure {
            manager.copyToClipboard(target)
        }
        XCTAssertGreaterThan(manager.item(byID: target.id)?.useCount ?? 0, 0)
    }

    @MainActor
    func testManagerAddImageDedupPerformance_20k() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        let duplicateData = Data(repeating: 0x7B, count: 1024)
        let duplicateHash = ClipboardItem.hash(for: duplicateData)
        historyStore.seed((0..<20_000).map { i in
            ClipboardItem(
                type: .image,
                imageHash: i == 100 ? duplicateHash : "hash-\(i)",
                imageFileName: "image-\(i).png"
            )
        })
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService()
        )

        measure {
            manager.addImageItem(imageData: duplicateData)
        }
        XCTAssertEqual(manager.items.filter { $0.imageHash == duplicateHash }.count, 1)
    }

    @MainActor
    func testManagerMergeFetchedSyncItemsPerformance_50kSmallBatch() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        let now = Date()
        historyStore.seed((0..<50_000).map { i in
            ClipboardItem(
                content: "local \(i)",
                type: .text,
                timestamp: now.addingTimeInterval(-Double(i + 20))
            )
        })
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService()
        )
        let incoming = (0..<20).map { i in
            ClipboardItem(
                content: "remote \(i)",
                type: .text,
                timestamp: now.addingTimeInterval(-Double(i))
            )
        }

        measure {
            manager.items = historyStore.items
            manager.mergeFetchedSyncItems(incoming)
        }

        XCTAssertEqual(manager.items.prefix(20).map(\.content), incoming.map(\.content))
    }

    @MainActor
    func testManagerAddImagePreservesKnownExtension() {
        let historyStore = InMemoryClipboardHistoryStore()
        let imageStore = InMemoryClipboardImageStore()
        let prefsStore = InMemoryAppPreferencesStore()
        prefsStore.maxHistoryCount = 0
        let manager = ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: InMemoryOCRService()
        )
        let data = Data(repeating: 0x4A, count: 1024)

        manager.addImageItem(imageData: data, fileExtension: "jpg")

        XCTAssertEqual(manager.items.first?.imageFileName?.hasSuffix(".jpg"), true)
        XCTAssertEqual(imageStore.storage.values.first, data)
    }

    @MainActor
    func testPrepareImageFileProducesHashAndStoredFile() async {
        let imageStore = InMemoryClipboardImageStore()
        let manager = ClipboardImageManager(imageStore: imageStore, ocrService: InMemoryOCRService())
        let data = Data(repeating: 0x5A, count: 1024)

        let prepared = await manager.prepareImageFile(data, fileExtension: "png")

        XCTAssertEqual(prepared.hash, ClipboardItem.hash(for: data))
        XCTAssertEqual(prepared.fileName?.hasSuffix(".png"), true)
        XCTAssertNil(prepared.inlineData)
        XCTAssertEqual(imageStore.storage[prepared.fileName ?? ""], data)
    }

    @MainActor
    func testFileImagePasteboardPayloadUsesLazyProvider() throws {
        let imageStore = FileClipboardImageStore(storageDirectory: tempDir)
        let manager = ClipboardImageManager(imageStore: imageStore, ocrService: InMemoryOCRService())
        let data = Data(repeating: 0x6B, count: 1024 * 1024)
        let fileName = "large-pasteboard.png"
        try imageStore.saveImageData(data, fileName: fileName)
        ImageCache.shared.clearAll()
        let item = ClipboardItem(type: .image, imageHash: ClipboardItem.hash(for: data), imageFileName: fileName)

        let payload = manager.pasteboardPayload(for: item)

        XCTAssertNil(payload?.data)
        XCTAssertNotNil(payload?.dataProvider)
        XCTAssertEqual(payload?.type, .png)
    }

    @MainActor
    func testLazyPasteboardProviderLoadsImageDataOnDemand() throws {
        let imageStore = FileClipboardImageStore(storageDirectory: tempDir)
        let data = Data(repeating: 0x7C, count: 1024)
        let fileName = "provider-demand.png"
        try imageStore.saveImageData(data, fileName: fileName)
        ImageCache.shared.clearAll()
        let provider = ClipboardImagePasteboardDataProvider(fileName: fileName, fileURL: imageStore.fileURL(for: fileName))
        let item = NSPasteboardItem()

        provider.pasteboard(nil, item: item, provideDataForType: .png)

        XCTAssertEqual(item.data(forType: .png), data)
    }

    func testImageThumbnailCacheDoesNotPopulateFullImageCache() {
        let imageData = makePNGData(width: 512, height: 512)
        let fileName = "large.png"
        ImageCache.shared.clearAll()

        let thumb = ImageCache.shared.thumbnail(for: fileName, maxPixelSize: 80) {
            imageData
        }

        XCTAssertNotNil(thumb)
        XCTAssertNil(ImageCache.shared.cachedSharedImage(for: fileName))
        XCTAssertNil(ImageCache.shared.data(for: fileName) { nil })
    }

    func testEncodedThumbnailAndLargeImageReadsDoNotRetainOriginal() {
        let cache = ImageCache()
        let png = makePNGData(width: 512, height: 512)
        XCTAssertNotNil(cache.thumbnailData(for: "image", maxPixelSize: 80) { png })
        XCTAssertNil(cache.data(for: "image") { nil })
        XCTAssertNotNil(cache.cachedThumbnail(for: "image", maxPixelSize: 80))
        let large = Data(repeating: 1, count: 2 * 1024 * 1024)
        XCTAssertEqual(cache.data(for: "large") { large }, large)
        XCTAssertNil(cache.data(for: "large") { nil })
    }

    func testConcurrentThumbnailRequestsShareLoadsAndInvalidateEverySize() throws {
        let cache = ImageCache()
        let png = makePNGData(width: 512, height: 512)
        let counter = NSCountedSet()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            let value = cache.thumbnailData(for: "shared", maxPixelSize: 160) {
                lock.withLock { counter.add("load") }
                return png
            }
            XCTAssertNotNil(value)
        }
        XCTAssertEqual(counter.count(for: "load"), 1)
        XCTAssertNotNil(cache.cachedThumbnail(for: "shared", maxPixelSize: 160))
        XCTAssertNotNil(cache.thumbnail(for: "shared", maxPixelSize: 80) { png })
        XCTAssertNotNil(cache.thumbnailData(for: "other", maxPixelSize: 80) { png })
        cache.removeShared(fileName: "shared")
        XCTAssertNil(cache.cachedThumbnail(for: "shared", maxPixelSize: 160))
        XCTAssertNil(cache.cachedThumbnail(for: "shared", maxPixelSize: 80))
        XCTAssertNotNil(cache.cachedThumbnail(for: "other", maxPixelSize: 80))
    }

    func testThumbnailLookaheadFollowsDirectionAndResetsOnPageChange() {
        let window = ThumbnailWindow()
        let first = UUID()
        let second = UUID()
        XCTAssertNil(window.next(after: 0, count: 10, revision: first))
        XCTAssertEqual(window.next(after: 1, count: 10, revision: first), 2)
        XCTAssertNil(window.next(after: 8, count: 10, revision: first))
        XCTAssertNil(window.next(after: 9, count: 10, revision: first))
        XCTAssertEqual(window.next(after: 8, count: 10, revision: first), 7)
        XCTAssertNil(window.next(after: 7, count: 10, revision: second))
        XCTAssertNil(window.next(after: 7, count: 10, revision: second))
        XCTAssertEqual(window.next(after: 6, count: 10, revision: second), 5)
        XCTAssertNil(window.next(after: 1, count: 10, revision: second))
        XCTAssertNil(window.next(after: 0, count: 10, revision: second))
        XCTAssertNil(window.next(after: 1, count: 0, revision: second))
    }

    func testImageRowTextRespectsLockAndPreservesFullAccessibilityText() throws {
        let recognized = "Design review at noon\nSecond line"
        let item = ClipboardItem(type: .image, ocrText: recognized, isSensitive: true)
        XCTAssertNil(ImageRowText(item: item, unlocked: false))
        let details = try XCTUnwrap(ImageRowText(item: item, unlocked: true))
        XCTAssertEqual(details.title, "Design review at noon")
        XCTAssertEqual(details.recognized, recognized)
        XCTAssertNil(ImageRowText(item: ClipboardItem(type: .image, ocrText: "one"), unlocked: false)?.title)
    }

    func testPanelRasterPreservesPixelsAndRejectsDamagedEntries() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let pixels = Data((0..<(160 * 80)).flatMap { i -> [UInt8] in [UInt8(i % 64), 64, 32, 128] })
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: 160, height: 80, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 640,
                                          space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let wide = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        XCTAssertNil(PanelRaster.encode(try XCTUnwrap(image.copy(colorSpace: wide))))
        var bytes = try XCTUnwrap(PanelRaster.encode(image))
        let restored = try XCTUnwrap(PanelRaster.decode(bytes))
        XCTAssertEqual(restored.width, image.width)
        XCTAssertEqual(restored.height, image.height)
        XCTAssertEqual(restored.bitmapInfo, image.bitmapInfo)
        XCTAssertEqual(restored.shouldInterpolate, image.shouldInterpolate)
        XCTAssertEqual(restored.colorSpace, image.colorSpace)
        let decoded = try XCTUnwrap(restored.dataProvider?.data) as Data
        XCTAssertEqual(decoded.prefix(pixels.count), pixels)
        XCTAssertNil(PanelRaster.decode(Data()))
        XCTAssertNil(PanelRaster.decode(bytes.dropLast()))
        bytes[bytes.count / 2] ^= 1
        XCTAssertNil(PanelRaster.decode(bytes))
    }

    func testPanelCacheMigratesPNGAndRebuildsCorruptRasterFromOriginal() throws {
        let cache = ImageCache()
        cache.configureThumbnailDiskCache(directory: tempDir)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 2560,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        let original = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(original, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let name = "migration.png"
        let size = ImageCache.panelThumbnailSize
        let png = try XCTUnwrap(cache.thumbnailData(for: name, maxPixelSize: size) { original as Data })
        cache.clearAll()
        let first = try XCTUnwrap(cache.loadPanelThumbnail(for: name) { nil })
        XCTAssertEqual(first.width, size)
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil).first)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.pathExtension, "lz4")
        cache.clearAll()
        let reloaded = try XCTUnwrap(cache.loadPanelThumbnail(for: name) { nil })
        XCTAssertEqual(reloaded.height, 80)
        XCTAssertNotNil(cache.thumbnailData(for: name, maxPixelSize: size) { nil }.flatMap(NSImage.init(data:)))
        cache.clearAll()
        try png.prefix(16).write(to: file)
        var calls = 0
        let rebuilt = cache.loadPanelThumbnail(for: name) {
            calls += 1
            return original as Data
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(rebuilt?.height, 80)
        cache.removeShared(fileName: name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testPanelThumbnailReusesDiskEntryWithoutRetainingFullImage() throws {
        let cache = ImageCache()
        let source = tempDir.appendingPathComponent("海边.png")
        let directory = tempDir.appendingPathComponent("thumbnails")
        cache.configureThumbnailDiskCache(directory: directory)
        try makePNGData(width: 640, height: 320).write(to: source)
        XCTAssertNotNil(cache.loadPanelThumbnail(at: source))
        let image = try XCTUnwrap(cache.cachedPanelThumbnail(for: source.lastPathComponent))
        XCTAssertEqual(image.size, NSSize(width: 160, height: 80))
        XCTAssertNil(cache.cachedSharedImage(for: source.lastPathComponent))
        cache.clearAll()
        try FileManager.default.removeItem(at: source)
        XCTAssertNotNil(cache.loadPanelThumbnail(at: source))
        XCTAssertEqual(cache.cachedPanelThumbnail(for: source.lastPathComponent)?.size, image.size)
        cache.removeShared(fileName: source.lastPathComponent)
        XCTAssertNil(cache.loadPanelThumbnail(at: source))
        XCTAssertNil(cache.cachedPanelThumbnail(for: source.lastPathComponent))
    }

    @MainActor
    func testPanelPrefetchSkipsSensitiveImagesAndStopsOnDismissal() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        let store = FileClipboardImageStore(storageDirectory: tempDir)
        let manager = ClipboardManager(
            storageDirectory: tempDir, startRuntimeServices: false,
            historyStore: InMemoryClipboardHistoryStore(), imageStore: store,
            preferencesStore: InMemoryAppPreferencesStore(), ocrService: InMemoryOCRService(), pasteboard: board
        )
        defer {
            manager.cancelThumbnailPrefetch()
            ImageCache.shared.clearAll()
            board.releaseGlobally()
        }
        let png = makePNGData(width: 320, height: 320)
        let hidden = UUID().uuidString + ".png"
        let visible = UUID().uuidString + ".png"
        try store.saveImageData(png, fileName: hidden)
        try store.saveImageData(png, fileName: visible)
        let locked = ClipboardItem(type: .image, imageFileName: hidden, isSensitive: true)
        manager.prefetchThumbnails(for: [locked, ClipboardItem(type: .image, imageFileName: visible)])
        manager.prefetchNextThumbnail(for: locked)
        for _ in 0..<100 where ImageCache.shared.cachedPanelThumbnail(for: visible) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(ImageCache.shared.cachedPanelThumbnail(for: visible))
        XCTAssertNil(ImageCache.shared.cachedPanelThumbnail(for: hidden))
        let next = UUID().uuidString + ".png"
        try store.saveImageData(png, fileName: next)
        manager.prefetchNextThumbnail(for: ClipboardItem(type: .image, imageFileName: next))
        manager.cancelThumbnailPrefetch()
        ImageCache.shared.clearAll()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(ImageCache.shared.cachedPanelThumbnail(for: next))
    }

    func testPanelThumbnailsReuseDecodedImageAndReleaseItOnDismissal() {
        let cache = ImageCache()
        let png = makePNGData(width: 512, height: 512)
        weak var weakImage: NSImage?
        autoreleasepool {
            XCTAssertNotNil(cache.loadPanelThumbnail(for: "panel") { png })
            weakImage = cache.cachedThumbnail(for: "panel", maxPixelSize: ImageCache.panelThumbnailSize)
            XCTAssertEqual(weakImage?.size.width, 160)
            _ = cache.loadPanelThumbnail(for: "panel") {
                XCTFail("Decoded thumbnail should be reused")
                return nil
            }
            XCTAssertTrue(weakImage === cache.cachedThumbnail(for: "panel", maxPixelSize: ImageCache.panelThumbnailSize))
            cache.clearAll()
        }
        XCTAssertNil(weakImage)
        XCTAssertNil(cache.cachedThumbnail(for: "panel", maxPixelSize: ImageCache.panelThumbnailSize))
        XCTAssertNotNil(cache.thumbnail(for: "direct", maxPixelSize: 80) {
            cache.clearAll()
            return png
        })
        XCTAssertNil(cache.cachedThumbnail(for: "direct", maxPixelSize: 80))
    }

    func testReopeningDoesNotWaitForAnOldThumbnailRequest() {
        let cache = ImageCache()
        let old = makePNGData(width: 160, height: 80)
        let current = makePNGData(width: 80, height: 160)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let finished = expectation(description: "Previous generation completed")
        DispatchQueue.global().async {
            _ = cache.loadPanelThumbnail(for: "same") {
                started.signal()
                _ = resume.wait(timeout: .now() + 3)
                return old
            }
            finished.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        cache.clearAll()
        XCTAssertNotNil(cache.loadPanelThumbnail(for: "same") { current })
        resume.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(cache.cachedThumbnail(for: "same", maxPixelSize: ImageCache.panelThumbnailSize)?.size, NSSize(width: 80, height: 160))
    }

    func testPanelDismissalDuringImageLoadDoesNotRepopulateCache() {
        let cache = ImageCache()
        let png = makePNGData(width: 512, height: 512)
        let result = cache.thumbnailData(for: "interrupted", maxPixelSize: 160) {
            cache.clearAll()
            return png
        }
        XCTAssertNotNil(result)
        XCTAssertNil(cache.cachedThumbnail(for: "interrupted", maxPixelSize: 160))
    }

    func testImageThumbnailDiskCacheAvoidsReloadingOriginalImage() {
        let imageData = makePNGData(width: 512, height: 512)
        let fileName = "disk-large.png"
        let cacheDir = tempDir.appendingPathComponent("thumbs", isDirectory: true)
        ImageCache.shared.clearAll()
        ImageCache.shared.configureThumbnailDiskCache(directory: cacheDir)

        let first = ImageCache.shared.thumbnailData(for: fileName, maxPixelSize: 80) {
            imageData
        }

        ImageCache.shared.clearAll()
        var loaderCalls = 0
        let second = ImageCache.shared.thumbnailData(for: fileName, maxPixelSize: 80) {
            loaderCalls += 1
            return nil
        }

        XCTAssertNotNil(first)
        XCTAssertEqual(second, first)
        XCTAssertEqual(loaderCalls, 0)
        let decoded = ImageCache.shared.cachedThumbnail(for: fileName, maxPixelSize: 80)
        XCTAssertEqual(decoded?.size, NSSize(width: 80, height: 80))
        XCTAssertTrue(decoded === ImageCache.shared.cachedThumbnail(for: fileName, maxPixelSize: 80))
    }

    @MainActor
    func testRuleEngineCachedPlanPerformance_200Rules() async {
        let engine = ClipboardRuleEngine()
        engine.rules = (0..<200).map { index in
            ClipboardRule(
                name: "rule-\(index)",
                isEnabled: true,
                trigger: .contentMatches(pattern: "keyword"),
                actions: [.autoPin],
                order: index
            )
        }
        let content = CapturedContent(kind: .text(content: "keyword text"), sourceBundleID: nil, sourceAppName: nil)

        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<20 {
            _ = await engine.process(content)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.3)
    }

    func testCSVExportPerformance_1k() {
        let items = makeItems(count: 1_000)
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("bench.csv")
        measure {
            try? service.exportCSV(to: destURL, items: items)
        }
    }

    func testMarkdownExportPerformance_1k() {
        let items = makeItems(count: 1_000)
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("bench.md")
        measure {
            try? service.exportMarkdown(to: destURL, items: items)
        }
    }

    func testFTSMigrationProducesResults() throws {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        let targetItem = ClipboardItem(content: "unique token benchmark content", type: .text)
        let otherItems = (0..<50).map { ClipboardItem(content: "unrelated item \($0)", type: .text) }
        try store.saveItems([targetItem] + otherItems)

        let results = store.searchFTS("unique token")
        XCTAssertFalse(results.isEmpty, "FTS search should return results for a known token")
        XCTAssertTrue(results.contains(targetItem.id), "FTS search should include the target item's UUID")
    }

    func testFTSEmptyQueryReturnsEmpty() throws {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        try store.saveItems([ClipboardItem(content: "hello world", type: .text)])
        XCTAssertTrue(store.searchFTS("").isEmpty, "Empty query should return empty array")
    }

    func testFTSReservedWordsOnlyFallsBackToLike() throws {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        let item = ClipboardItem(content: "AND OR NOT", type: .text)
        try store.saveItems([item])
        XCTAssertEqual(store.searchFTS("AND OR NOT"), [item.id])
        XCTAssertTrue(store.searchFTS("NEAR").isEmpty)
    }

    func testFTSSanitizesMetacharacters() throws {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        let item = ClipboardItem(content: "safe content", type: .text)
        try store.saveItems([item])
        XCTAssertTrue(store.searchFTS("query:*-(unsafe)^").isEmpty)
        XCTAssertTrue(store.searchFTS("\"quoted\" OR (AND)").isEmpty)
        XCTAssertEqual(store.searchFTS("safe"), [item.id])
    }

    func testCSVExportHeaderAndRowCount() throws {
        let items = makeItems(count: 5)
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("test.csv")
        try service.exportCSV(to: destURL, items: items)

        let csv = try String(contentsOf: destURL, encoding: .utf8)
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 6, "CSV should have 1 header + 5 data rows")
        XCTAssertEqual(lines[0], "timestamp,type,content,source_app,is_pinned,ocr_text")
    }

    func testCSVExportEscapesSpecialCharacters() throws {
        let items = [
            ClipboardItem(content: "value,with,commas", type: .text),
            ClipboardItem(content: "value \"quoted\"", type: .text),
        ]
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("special.csv")
        try service.exportCSV(to: destURL, items: items)

        let csv = try String(contentsOf: destURL, encoding: .utf8)
        XCTAssertTrue(csv.contains("\"value,with,commas\""), "Comma-containing field must be quoted")
        XCTAssertTrue(csv.contains("\"value \"\"quoted\"\"\""), "Double-quoted field must use RFC 4180 escaping")
    }

    func testCSVExportPinnedFlagIsCorrect() throws {
        let pinned    = ClipboardItem(content: "pinned item", type: .text, isPinned: true)
        let unpinned  = ClipboardItem(content: "unpinned item", type: .text, isPinned: false)
        let service   = makeDataPortService()
        let destURL   = tempDir.appendingPathComponent("pinned.csv")
        try service.exportCSV(to: destURL, items: [pinned, unpinned])

        let csv = try String(contentsOf: destURL, encoding: .utf8)
        let lines = csv.components(separatedBy: "\n")
        XCTAssertTrue(lines[1].contains(",1,"), "Pinned row should have is_pinned=1")
        XCTAssertTrue(lines[2].contains(",0,"), "Unpinned row should have is_pinned=0")
    }

    func testMarkdownExportContainsTableHeader() throws {
        let items = makeItems(count: 3)
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("test.md")
        try service.exportMarkdown(to: destURL, items: items)

        let md = try String(contentsOf: destURL, encoding: .utf8)
        XCTAssertTrue(md.hasPrefix("# Clipboard History"), "Markdown must start with h1 heading")
        XCTAssertTrue(md.contains("| # | Time | Type | Content | App | Pinned |"), "Must include table header row")
        XCTAssertTrue(md.contains("|---|"), "Must include table separator row")
    }

    func testMarkdownExportRowCountMatchesItems() throws {
        let count = 7
        let items = makeItems(count: count)
        let service = makeDataPortService()
        let destURL = tempDir.appendingPathComponent("rows.md")
        try service.exportMarkdown(to: destURL, items: items)

        let md = try String(contentsOf: destURL, encoding: .utf8)
        let dataRows = md.components(separatedBy: "\n").filter { $0.hasPrefix("| ") && !$0.hasPrefix("| #") && !$0.hasPrefix("|---") }
        XCTAssertEqual(dataRows.count, count, "Markdown should contain one data row per item")
    }

    func testMaccyImportRejectsNonMaccyDatabase() throws {
        let invalidDBURL = tempDir.appendingPathComponent("invalid.sqlite")
        try "not a sqlite database".write(to: invalidDBURL, atomically: true, encoding: .utf8)

        let service = makeDataPortService()
        XCTAssertThrowsError(
            try service.importMaccy(from: invalidDBURL, existingItems: [], mode: .replace)
        ) { error in
            XCTAssertTrue(error is DataPortError, "Should throw DataPortError, got \(type(of: error))")
        }
    }

    func testAlfredImportRejectsNonAlfredDatabase() throws {
        let invalidDBURL = tempDir.appendingPathComponent("invalid_alfred.sqlite")
        try "not a sqlite database".write(to: invalidDBURL, atomically: true, encoding: .utf8)

        let service = makeDataPortService()
        XCTAssertThrowsError(
            try service.importAlfred(from: invalidDBURL, existingItems: [], mode: .replace)
        ) { error in
            XCTAssertTrue(error is DataPortError, "Should throw DataPortError, got \(type(of: error))")
        }
    }
}
