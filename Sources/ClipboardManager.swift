import Foundation
import AppKit
import SwiftUI
import os

@MainActor
class ClipboardManager: ObservableObject {
    private enum Defaults {
        static let maxHistoryCount = 50_000
        static let autoCleanupInterval = 0
        static let hotWindowCount = 2_000
    }

    private var history: [ClipboardItem] = []
    var items: [ClipboardItem] {
        get { history }
        set {
            objectWillChange.send()
            history = newValue
        }
        _modify {
            objectWillChange.send()
            yield &history
        }
    }
    @Published var maxHistoryCount: Int = Defaults.maxHistoryCount {
        didSet {
            guard oldValue != maxHistoryCount else { return }
            trimToLimit()
            saveItems()
            prefs.saveMaxHistoryCount(maxHistoryCount)
        }
    }
    @Published var autoCleanupInterval: Int = Defaults.autoCleanupInterval {
        didSet {
            guard oldValue != autoCleanupInterval else { return }
            configureCleanupTimer()
            cleanupOldItems()
            prefs.saveAutoCleanupInterval(autoCleanupInterval)
        }
    }
    @Published var smartPasteEnabled: Bool = true {
        didSet {
            guard oldValue != smartPasteEnabled else { return }
            prefs.saveSmartPasteEnabled(smartPasteEnabled)
        }
    }
    @Published var lastSmartPasteDescription: String?
    @Published private(set) var historyRevision: UInt64 = 0
    @Published private(set) var totalStoredCount: Int = 0
    @Published var hotWindowCount: Int = Defaults.hotWindowCount {
        didSet {
            let normalized = Self.normalizedHotWindowCount(hotWindowCount)
            if normalized != hotWindowCount {
                hotWindowCount = normalized
                return
            }
            guard oldValue != hotWindowCount else { return }
            if isInitializing { return }
            prefs.saveHotWindowCount(hotWindowCount)
            if hotWindowCount > oldValue {
                expandHotWindowIfNeeded()
            } else {
                enforceHotWindowInMemory()
            }
            noteHistoryMutation()
        }
    }
    private lazy var pasteCoordinator = ClipboardPasteCoordinator(
        pasteboard: pasteboard,
        smartPasteEnabled: { [weak self] in self?.smartPasteEnabled == true },
        imagePayload: { [weak self] item in self?.imageManager.pasteboardPayload(for: item) },
        didWrite: { [weak self] item, description in
            guard let self else { return }
            if let description { self.lastSmartPasteDescription = description }
            self.monitor.acknowledgeChangeCount()
            self.incrementUseCount(for: item.id)
        }
    )

    private let pasteboard: NSPasteboard
    var pasteboardChangeCount: Int { pasteboard.changeCount }
    private var startupMaintenance: Task<Void, Never>?
    private var cleanupTimer: Timer?
    private var cachedExcludedBundleIDs: Set<String> = ClipboardManager.defaultExcludedBundleIDs
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "Storage")
    private let storageDirectory: URL
    private let historyStore: ClipboardHistoryStore
    private let monitor: ClipboardMonitor
    private let persistence: ClipboardPersistenceCoordinator
    let ruleEngine = ClipboardRuleEngine()
    private let ruleStore: ClipboardRuleStore
    private let embeddings = ClipboardEmbeddingCache()
    private let startupOCRMigrationLimit = 24
    private let historyIndex = ClipboardHistoryIndex()
    private var ocrQueue: ClipboardOCRQueue!
    private var expirySweepTimer: Timer?

    let imageManager: ClipboardImageManager
    private let prefs: ClipboardPreferencesManager
    private var ingestPipeline: ClipboardIngestPipeline!
    private var isInitializing = true
    private var deletedIDTombstones: Set<UUID> = []
    private var deletionsSinceMemoryRelease = 0
    private var coldTrimPending = false

    var pendingOCRQueueDepth: Int { ocrQueue?.depth ?? 0 }
    private var itemByID: ClipboardItemLookup { historyIndex.lookup(in: items) }
    
    static let defaultExcludedBundleIDs: Set<String> = [
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane"
    ]
    
    var excludedBundleIDs: Set<String> {
        get { cachedExcludedBundleIDs }
        set {
            guard newValue != cachedExcludedBundleIDs else { return }
            cachedExcludedBundleIDs = newValue
            monitor.excludedBundleIDs = newValue
            persistExcludedBundleIDs()
        }
    }
    
    private var cachedPinnedCount: Int = 0
    private var pinnedCount: Int { cachedPinnedCount }

    private func rebuildItemIndexes() {
        historyIndex.rebuild(from: items)
    }

    private func indexForItem(id: UUID) -> Int? {
        historyIndex.index(for: id, items: items)
    }

    private func insertItemIntoIndexes(_ item: ClipboardItem, at index: Int) {
        deletedIDTombstones.remove(item.id)
        historyIndex.insert(item, at: index, items: items, pinnedCount: cachedPinnedCount)
    }

    private func deleteItemsFromMemory(ids: Set<UUID>, originals: [ClipboardItem]? = nil) -> [ClipboardItem] {
        guard !ids.isEmpty else { return [] }
        var removed: [ClipboardItem] = []
        var singleIndex: Int?
        if ids.count <= 16 {
            var offsets: [(index: Int, item: ClipboardItem)] = []
            offsets.reserveCapacity(ids.count)
            for id in ids {
                if let index = indexForItem(id: id) {
                    offsets.append((index, items[index]))
                }
            }
            for pair in offsets.sorted(by: { $0.index > $1.index }) {
                items.remove(at: pair.index)
                removed.append(pair.item)
            }
            if offsets.count == 1 { singleIndex = offsets[0].index }
        } else {
            items.removeAll { item in
                guard ids.contains(item.id) else { return false }
                removed.append(item)
                return true
            }
        }
        let removedHotItems = !removed.isEmpty
        if removed.count < ids.count {
            let hotIDs = Set(removed.map(\.id))
            for id in ids where !hotIDs.contains(id) {
                if let item = historyIndex.additional[id] { removed.append(item) }
            }
        }
        historyIndex.remove(originals ?? removed)
        if let singleIndex {
            historyIndex.didRemove(at: singleIndex, from: items, pinnedCount: cachedPinnedCount)
        } else if removedHotItems {
            historyIndex.rebuildPositions(items)
        }
        ocrQueue?.remove(ids: ids)
        embeddings.remove(ids)
        if removed.contains(where: \.isPinned) { recomputePinnedCount() }
        totalStoredCount = max(0, totalStoredCount - removed.count)
        deletedIDTombstones.formUnion(ids)
        SpotlightIndexService.shared.deindexItems(ids: ids)
        return removed
    }

    private func removeHistoryItems(_ targets: [ClipboardItem], wipeFirst: Bool = false) {
        guard !targets.isEmpty else { return }
        if wipeFirst {
            for item in targets {
                var wiped = item
                ClipboardHistoryMaintenance.wipePayload(&wiped)
                if let index = indexForItem(id: item.id) {
                    items[index] = wiped
                } else if let index = items.firstIndex(where: { $0.id == item.id }) {
                    items[index] = wiped
                }
            }
        }
        let ids = Set(targets.map(\.id))
        var removed = deleteItemsFromMemory(ids: ids, originals: wipeFirst ? targets : nil)
        if removed.count != targets.count {
            let remainingIDs = ids.subtracting(Set(removed.map(\.id)))
            if !remainingIDs.isEmpty {
                let fallback = items.filter { remainingIDs.contains($0.id) }
                items.removeAll { remainingIDs.contains($0.id) }
                ocrQueue?.remove(ids: remainingIDs)
                recomputePinnedCount()
                totalStoredCount = max(0, totalStoredCount - fallback.count)
                deletedIDTombstones.formUnion(remainingIDs)
                removed.append(contentsOf: fallback)
                rebuildItemIndexes()
            }
        }
        deleteImageFiles(for: removed)
        persistDeletedIDsIncrementally(ids)
        noteHistoryMutation()
    }

    private func incrementUseCount(for id: UUID) {
        guard !deletedIDTombstones.contains(id) else { return }
        let previous: Int
        if let current = itemByID[id] {
            previous = current.useCount
        } else if let pending = persistence.pendingUseCount(for: id) {
            previous = pending
        } else if let store = historyStore as? SQLiteHistoryStore {
            guard let count = store.useCount(for: id) else { return }
            previous = count
        } else {
            guard let item = try? historyStore.loadItem(id: id) else { return }
            previous = item.useCount
        }
        let count = max(previous, persistence.pendingUseCount(for: id) ?? 0) + 1
        historyIndex.setUseCount(count, for: id)
        if let index = indexForItem(id: id) {
            items[index].useCount = count
        }
        persistence.scheduleUseCount(id: id, useCount: count)
    }

    private func noteHistoryMutation() {
        historyRevision &+= 1
    }

    private func deleteImageFiles(for removedItems: [ClipboardItem]) {
        imageManager.removeImages(for: removedItems, keeping: items, history: historyStore)
    }

    private func persistItemIncrementally(_ item: ClipboardItem, indexText: Bool = false) {
        guard indexText, ClipboardEmbeddingPolicy.isEligible(item), historyStore is SQLiteHistoryStore else {
            persistence.upsert(item)
            return
        }
        persistence.upsert(item) { [weak self] id, _ in
            guard let self, let current = self.item(byID: id) else { return }
            self.embeddings.schedule(current, in: self.historyStore)
        }
    }

    private func persistDeletedIDsIncrementally(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        embeddings.remove(ids)
        persistence.delete(ids: ids) { [weak self] in
            guard let self else { return }
            self.deletedIDTombstones.subtract(ids)
            self.deletionsSinceMemoryRelease += ids.count
            if self.deletionsSinceMemoryRelease >= 256 && self.deletedIDTombstones.isEmpty {
                self.deletedIDTombstones.removeAll()
                self.releaseUnusedMemory()
            }
        }
    }

    private func recomputePinnedCount() {
        cachedPinnedCount = items.reduce(0) { $0 + ($1.isPinned ? 1 : 0) }
    }
    
    init(
        storageDirectory: URL? = nil,
        startRuntimeServices: Bool = true,
        historyStore: ClipboardHistoryStore? = nil,
        imageStore: ClipboardImageStore? = nil,
        preferencesStore: AppPreferencesStore? = nil,
        ocrService: OCRServiceProtocol? = nil,
        pasteboard: NSPasteboard = .general
    ) {
        self.pasteboard = pasteboard
        let resolvedStorageDirectory: URL
        if let storageDirectory {
            resolvedStorageDirectory = storageDirectory
        } else {
            resolvedStorageDirectory = AppStoragePaths.defaultStorageDirectory()
        }
        self.storageDirectory = resolvedStorageDirectory
        if let historyStore {
            self.historyStore = historyStore
        } else {
            let sqliteStore = SQLiteHistoryStore(storageDirectory: resolvedStorageDirectory)
            sqliteStore.migrateFromJSON(storageDirectory: resolvedStorageDirectory)
            self.historyStore = sqliteStore
        }
        let resolvedImageStore = imageStore ?? FileClipboardImageStore(storageDirectory: resolvedStorageDirectory)
        let resolvedPreferencesStore = preferencesStore ?? JSONAppPreferencesStore(storageDirectory: resolvedStorageDirectory)
        let resolvedOCR = ocrService ?? VisionOCRService.shared

        self.imageManager = ClipboardImageManager(imageStore: resolvedImageStore, ocrService: resolvedOCR)
        self.prefs = ClipboardPreferencesManager(preferencesStore: resolvedPreferencesStore)
        self.monitor = ClipboardMonitor(pasteboard: pasteboard)
        self.persistence = ClipboardPersistenceCoordinator(
            historyStore: self.historyStore,
            logger: self.logger
        )
        self.persistence.onSensitivePersistFailure = {
            UserNotifier.shared.show(LanguageManager.shared.l("storage.sensitiveNotSaved"), kind: .warning, duration: 6.0)
        }
        self.ruleStore = JSONClipboardRuleStore(storageDirectory: resolvedStorageDirectory)
        
        try? FileManager.default.createDirectory(at: self.storageDirectory, withIntermediateDirectories: true)
        loadExcludedBundleIDs()
        loadRules()
        if let v = prefs.loadHotWindowCount() {
            hotWindowCount = Self.normalizedHotWindowCount(v)
        }
        loadItems()
        recomputePinnedCount()
        if imageManager.migrateLegacyInlineImages(items: &items) {
            rebuildItemIndexes()
            saveItems(immediately: true)
        }
        loadScalarPreferences()
        loadSmartPasteEnabled()
        DispatchQueue.main.async { [weak self] in
            self?.cleanupOldItems()
        }
        isInitializing = false
        configureOCRQueue()
        scheduleDeferredStartupMaintenance()
        configureCapturePipeline()
        configureRuntimeCallbacks(startRuntimeServices: startRuntimeServices)
    }

    private func configureOCRQueue() {
        ocrQueue = ClipboardOCRQueue(
            imageManager: imageManager,
            itemProvider: { [weak self] id in
                self?.itemByID[id]
            },
            onRecognized: { [weak self] id, ocrText in
                guard let self else { return }
                guard var item = self.itemByID[id] else { return }
                item.ocrText = ocrText
                self.historyIndex.setAdditional(item)
                if let idx = self.indexForItem(id: id),
                   idx < self.items.count, self.items[idx].id == id {
                    self.items[idx] = item
                    self.noteHistoryMutation()
                }
                self.persistItemIncrementally(item)
                SpotlightIndexService.shared.indexItem(item)
            }
        )
    }

    private func scheduleDeferredStartupMaintenance() {
        startupMaintenance = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                if let self { self.imageManager.pruneImages(keeping: self.items, history: self.historyStore) }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                self?.migrateOCRForExistingImages()
            } catch {}
        }
    }

    private func configureCapturePipeline() {
        ingestPipeline = ClipboardIngestPipeline(ruleEngine: ruleEngine) { [weak self] content, sensitive, expiry, pin in
            self?.storeCapture(content, isSensitive: sensitive, expiresAt: expiry, autoPin: pin)
        }
    }

    private func configureRuntimeCallbacks(startRuntimeServices: Bool) {
        monitor.excludedBundleIDs = cachedExcludedBundleIDs
        monitor.onCapture = { [weak self] content in
            self?.ingestPipeline.handle(content)
        }
        if startRuntimeServices {
            monitor.start()
            configureCleanupTimer()
            configureExpirySweepTimer()
        }
    }

    
    deinit {
        startupMaintenance?.cancel()
        thumbnailPrefetch?.cancel()
        pendingMemoryRelease?.cancel()
        monitor.stop()
        cleanupTimer?.invalidate()
        expirySweepTimer?.invalidate()
    }
    
    private func configureCleanupTimer() {
        cleanupTimer?.invalidate()
        guard autoCleanupInterval > 0 else {
            cleanupTimer = nil
            return
        }
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cleanupOldItems() }
        }
    }

    private func configureExpirySweepTimer() {
        expirySweepTimer?.invalidate()
        expirySweepTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.purgeExpiredItems() }
        }
    }
    
    func resolvedImage(for item: ClipboardItem) -> NSImage? {
        imageManager.resolvedImage(for: item)
    }

    func imageFileURL(for item: ClipboardItem) -> URL? {
        imageManager.imageFileURL(for: item)
    }

    private var thumbnailPrefetch: Task<Void, Never>?
    private var nextThumbnail: Task<Void, Never>?

    func cancelThumbnailPrefetch() {
        nextThumbnail?.cancel()
        nextThumbnail = nil
        thumbnailPrefetch?.cancel()
        thumbnailPrefetch = nil
    }

    private func thumbnailURL(for item: ClipboardItem) -> URL? {
        guard item.type == .image, !item.isSensitive, let url = imageManager.imageFileURL(for: item),
              ImageCache.shared.cachedPanelThumbnail(for: url.lastPathComponent) == nil else { return nil }
        return url
    }

    func prefetchNextThumbnail(for item: ClipboardItem) {
        guard let url = thumbnailURL(for: item) else { return }
        nextThumbnail?.cancel()
        nextThumbnail = Task.detached(priority: .utility) {
            _ = ImageCache.shared.loadPanelThumbnail(at: url)
        }
    }

    func prefetchThumbnails(for items: [ClipboardItem], limit: Int = 6) {
        cancelThumbnailPrefetch()
        let urls = items.prefix(limit).compactMap { thumbnailURL(for: $0) }
        guard !urls.isEmpty else { return }
        thumbnailPrefetch = Task.detached(priority: .utility) {
            for url in urls {
                guard !Task.isCancelled else { return }
                _ = ImageCache.shared.loadPanelThumbnail(at: url)
            }
        }
    }

    private func loadExcludedBundleIDs() {
        if let stored = prefs.loadExcludedBundleIDs() {
            cachedExcludedBundleIDs = stored
        }
    }
    
    private func loadScalarPreferences() {
        if let v = prefs.loadMaxHistoryCount() { maxHistoryCount = max(0, v) }
        if let v = prefs.loadAutoCleanupInterval() { autoCleanupInterval = max(0, v) }
        if let v = prefs.loadHotWindowCount() { hotWindowCount = Self.normalizedHotWindowCount(v) }
    }

    static func normalizedHotWindowCount(_ value: Int) -> Int {
        let allowed = [500, 1_000, 2_000, 5_000, 10_000]
        if allowed.contains(value) { return value }
        return Defaults.hotWindowCount
    }

    private func enforceHotWindowInMemory() {
        guard let enforced = ClipboardHistoryOrdering.enforceHotWindow(items, hotWindowCount: hotWindowCount) else {
            cachedPinnedCount = items.reduce(0) { $0 + ($1.isPinned ? 1 : 0) }
            return
        }
        items = enforced
        rebuildItemIndexes()
        embeddings.retainOnly(Set(items.map(\.id)))
        recomputePinnedCount()
    }

    private func expandHotWindowIfNeeded() {
        do {
            let loaded = try historyStore.loadItems(limit: hotWindowCount)
            guard loaded.count > items.count else { return }
            let existing = Set(items.map(\.id))
            let missing = loaded.filter { !existing.contains($0.id) && !deletedIDTombstones.contains($0.id) }
            guard !missing.isEmpty else { return }
            items = ClipboardHistoryOrdering.mergeMissingByPinAndTimestamp(existing: items, missing: missing)
            rebuildItemIndexes()
            recomputePinnedCount()
        } catch {
            logger.error("Failed to expand hot window: \(error.localizedDescription)")
        }
    }

    
    private func persistExcludedBundleIDs() {
        prefs.saveExcludedBundleIDs(cachedExcludedBundleIDs)
    }
    
    private func insertionIndexForNewItem(isPinned: Bool) -> Int {
        if isPinned { return 0 }
        return min(max(0, cachedPinnedCount), items.count)
    }

    @discardableResult
    private func insertNewHistoryItem(
        _ item: ClipboardItem,
        duplicateIDs: Set<UUID>,
        scheduleEmbedding: Bool = false,
        enqueueOCR: Bool = false
    ) -> ClipboardItem {
        let removedItems = deleteItemsFromMemory(ids: duplicateIDs)
        deleteImageFiles(for: removedItems)
        persistDeletedIDsIncrementally(duplicateIDs)
        if item.isPinned {
            cachedPinnedCount += 1
        }
        let insertAt = insertionIndexForNewItem(isPinned: item.isPinned)
        items.insert(item, at: insertAt)
        insertItemIntoIndexes(item, at: insertAt)
        SpotlightIndexService.shared.indexItem(item)
        trimToLimit(afterInsertion: true)
        persistItemIncrementally(item, indexText: scheduleEmbedding)
        if enqueueOCR {
            self.enqueueOCR(for: item.id)
        }
        totalStoredCount += 1
        noteHistoryMutation()
        return item
    }

    func addManualItem(_ input: ManualHistoryInput) async throws -> ClipboardItem {
        let content = CapturedContent(
            kind: try input.kind(),
            sourceBundleID: Bundle.main.bundleIdentifier,
            sourceAppName: LanguageManager.shared.l("app.title")
        )
        guard let record = await ingestPipeline.resolve(content) else { throw ManualHistoryError.discarded }
        try Task.checkCancellation()
        if !record.pin && maxHistoryCount > 0 && pinnedCount >= maxHistoryCount {
            throw ManualHistoryError.full
        }
        switch record.content.kind {
        case .text(let text):
            guard ManualHistoryInput.hasContent(text) else { throw ManualHistoryError.discarded }
            return addTextItem(
                content: text, sourceBundleID: content.sourceBundleID, sourceAppName: content.sourceAppName,
                isSensitive: record.sensitive, expiresAt: record.expiry, autoPin: record.pin
            )
        case .imageFile(let data, let ext):
            let image = await imageManager.prepareImageFile(data, fileExtension: ext, preserveOriginal: true)
            guard let name = image.fileName else { throw ManualHistoryError.saveFailed }
            if Task.isCancelled {
                imageManager.imageStore.deleteImageFile(named: name)
                throw CancellationError()
            }
            return insertPreparedImage(
                image, sourceBundleID: content.sourceBundleID, sourceAppName: content.sourceAppName,
                isSensitive: record.sensitive, expiresAt: record.expiry, autoPin: record.pin
            )
        default:
            throw ManualHistoryError.saveFailed
        }
    }

    @discardableResult
    func addTextItem(content: String, sourceBundleID: String? = nil, sourceAppName: String? = nil, isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false) -> ClipboardItem {
        let item = ClipboardItem(content: content, type: .text, isPinned: autoPin, sourceBundleID: sourceBundleID, sourceAppName: sourceAppName, isSensitive: isSensitive, expiresAt: expiresAt)
        let duplicateIDs = historyIndex.unpinnedIDsByContentKey[ClipboardContentIndexKey(type: .text, content: item.text)] ?? []
        return insertNewHistoryItem(item, duplicateIDs: duplicateIDs, scheduleEmbedding: true)
    }

    @discardableResult
    func addRichTextItem(content: String, rtfData: Data, sourceBundleID: String? = nil, sourceAppName: String? = nil, isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false) -> ClipboardItem {
        let item = ClipboardItem(content: content, rtfData: rtfData, type: .richText, isPinned: autoPin, sourceBundleID: sourceBundleID, sourceAppName: sourceAppName, isSensitive: isSensitive, expiresAt: expiresAt)
        let duplicateIDs = historyIndex.unpinnedIDsByContentKey[ClipboardContentIndexKey(type: .richText, content: item.text)] ?? []
        return insertNewHistoryItem(item, duplicateIDs: duplicateIDs, scheduleEmbedding: true)
    }

    @discardableResult
    func addImageItem(imageData: Data, sourceBundleID: String? = nil, sourceAppName: String? = nil, fileExtension: String? = nil, isScreenshot: Bool = false, isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false) -> ClipboardItem {
        let hash = ClipboardItem.hash(for: imageData)
        let duplicateIDs = historyIndex.unpinnedImageIDsByHash[hash] ?? []
        let (storedFileName, inlineImageData) = imageManager.saveImageFile(imageData, fileExtension: fileExtension)
        let newItem = ClipboardItem(
            id: UUID(),
            imageData: inlineImageData,
            type: .image,
            isPinned: autoPin,
            imageHash: hash,
            imageFileName: storedFileName,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName,
            isSensitive: isSensitive,
            expiresAt: expiresAt,
            isScreenshot: isScreenshot
        )
        return insertNewHistoryItem(newItem, duplicateIDs: duplicateIDs, enqueueOCR: true)
    }

    func prepareAndAddImageItem(imageData: Data, sourceBundleID: String? = nil, sourceAppName: String? = nil, fileExtension: String? = nil, isScreenshot: Bool = false, isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false) {
        Task { [weak self] in
            guard let self else { return }
            let prepared = await self.imageManager.prepareImageFile(imageData, fileExtension: fileExtension)
            self.insertPreparedImage(
                prepared,
                sourceBundleID: sourceBundleID,
                sourceAppName: sourceAppName,
                isScreenshot: isScreenshot,
                isSensitive: isSensitive,
                expiresAt: expiresAt,
                autoPin: autoPin
            )
        }
    }

    @discardableResult
    private func insertPreparedImage(_ prepared: PreparedClipboardImage, sourceBundleID: String? = nil, sourceAppName: String? = nil, isScreenshot: Bool = false, isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false) -> ClipboardItem {
        let duplicateIDs = historyIndex.unpinnedImageIDsByHash[prepared.hash] ?? []
        let newItem = ClipboardItem(
            id: UUID(),
            imageData: prepared.inlineData,
            type: .image,
            isPinned: autoPin,
            imageHash: prepared.hash,
            imageFileName: prepared.fileName,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName,
            isSensitive: isSensitive,
            expiresAt: expiresAt,
            isScreenshot: isScreenshot
        )
        return insertNewHistoryItem(newItem, duplicateIDs: duplicateIDs, enqueueOCR: true)
    }

    @discardableResult
    func addFileURLItem(paths: [String], sourceBundleID: String? = nil, sourceAppName: String? = nil,
                         isSensitive: Bool = false, expiresAt: Date? = nil, autoPin: Bool = false, isScreenshot: Bool = false) -> ClipboardItem {
        guard !paths.isEmpty else { return ClipboardItem(content: "", type: .fileURL) }
        let content = ClipboardContentCodec.encodeFilePaths(paths)
        let item = ClipboardItem(content: content, type: .fileURL, isPinned: autoPin,
                                 sourceBundleID: sourceBundleID, sourceAppName: sourceAppName,
                                 isSensitive: isSensitive, expiresAt: expiresAt, isScreenshot: isScreenshot)
        let duplicateIDs = historyIndex.unpinnedIDsByContentKey[ClipboardContentIndexKey(type: .fileURL, content: item.text)] ?? []
        return insertNewHistoryItem(item, duplicateIDs: duplicateIDs)
    }

    @discardableResult
    func copyToClipboard(_ item: ClipboardItem, asPlainText: Bool = false, formattingFor bundleID: String? = nil) -> Bool {
        guard pasteCoordinator.copy(item, asPlainText: asPlainText, formattingFor: bundleID) else {
            UserNotifier.shared.show(LanguageManager.shared.l("copy.failed"), kind: .warning)
            return false
        }
        return true
    }

    func deleteItem(_ item: ClipboardItem) {
        guard resolveItemIncludingColdStorage(id: item.id) != nil else { return }
        let removedItems = deleteItemsFromMemory(ids: [item.id])
        deleteImageFiles(for: removedItems)
        persistDeletedIDsIncrementally([item.id])
        noteHistoryMutation()
    }
    
    func togglePin(_ item: ClipboardItem) {
        let existingIndex = indexForItem(id: item.id)
        var candidates = items
        let index: Int
        if let existing = existingIndex {
            index = existing
        } else {
            guard let stored = resolveItemIncludingColdStorage(id: item.id) else { return }
            index = candidates.endIndex
            candidates.append(stored)
        }
        guard let result = ClipboardHistoryOrdering.reorderedAfterTogglingPin(items: candidates, at: index) else { return }
        items = result.items
        cachedPinnedCount = result.pinnedCount
        rebuildItemIndexes()
        saveItems()
        noteHistoryMutation()
    }

    func moveItem(id: UUID, before destinationID: UUID) {
        reorderItem(id: id, relativeTo: destinationID, placeBefore: true)
    }

    func moveItem(id: UUID, after destinationID: UUID) {
        reorderItem(id: id, relativeTo: destinationID, placeBefore: false)
    }

    private func reorderItem(id: UUID, relativeTo destinationID: UUID, placeBefore: Bool) {
        guard let next = ClipboardHistoryOrdering.movingItem(
            id: id,
            toDestinationID: destinationID,
            in: items,
            placeBefore: placeBefore
        ), next.map(\.id) != items.map(\.id) else { return }
        items = next
        recomputePinnedCount()
        rebuildItemIndexes()
        saveItems()
        noteHistoryMutation()
    }
    
    func clearAll() {
        let plan = ClipboardHistoryMaintenance.planClearUnpinned(items: items)
        guard !plan.removedIDs.isEmpty || totalStoredCount != plan.remainingItems.count else {
            cachedPinnedCount = plan.remainingItems.count
            return
        }
        deletedIDTombstones.formUnion(plan.removedIDs)
        items = plan.remainingItems
        rebuildItemIndexes()
        deleteImageFiles(for: plan.removedItems)
        do {
            let deleted = try historyStore.deleteUnpinned()
            totalStoredCount = items.count
            persistDeletedIDsIncrementally(plan.removedIDs.subtracting(deleted))
            if historyStore is SQLiteHistoryStore {
                deletedIDTombstones.subtract(deleted)
            } else {
                deletedIDTombstones.formUnion(deleted)
            }
            embeddings.remove(deleted.union(plan.removedIDs))
        } catch {
            logger.error("Failed to clear unpinned history: \(error.localizedDescription)")
            if !plan.removedIDs.isEmpty {
                persistDeletedIDsIncrementally(plan.removedIDs)
            }
        }
        if !plan.removedItems.isEmpty || totalStoredCount != items.count {
            SpotlightIndexService.shared.deindexAll()
            if !items.isEmpty { SpotlightIndexService.shared.indexItems(items) }
        }
        cachedPinnedCount = items.count
        noteHistoryMutation()
    }
    
    @discardableResult
    func clearSensitiveItems() -> Int {
        let targets = ClipboardHistoryMaintenance.sensitiveItems(in: items)
        guard !targets.isEmpty else { return 0 }
        removeHistoryItems(targets, wipeFirst: true)
        return targets.count
    }
    
    @discardableResult
    func updateItemContent(_ item: ClipboardItem, newContent: String) -> ClipboardItem? {
        guard var edited = resolveItemIncludingColdStorage(id: item.id) else { return nil }
        edited.content = newContent
        edited.rtfData = nil
        embeddings.remove([edited.id])
        if let index = indexForItem(id: item.id) {
            historyIndex.replaceText(of: items[index], with: edited)
            items[index] = edited
            persistItemIncrementally(edited, indexText: true)
        } else {
            historyIndex.setAdditional(edited)
            persistence.upsert(edited) { [weak self, text = edited.text] id, persisted in
                guard let self, let current = self.item(byID: id), current.text == text else { return }
                self.embeddings.schedule(current, in: self.historyStore)
                if persisted && self.indexForItem(id: id) == nil { self.historyIndex.discardAdditional(id) }
            }
        }
        SpotlightIndexService.shared.indexItem(edited)
        noteHistoryMutation()
        return edited
    }

    func forceRefreshClipboard() {
        monitor.checkClipboard()
    }

    func refreshClipboardAndDrain(timeout: TimeInterval = 2.0) async {
        monitor.checkClipboard()
        await ingestPipeline?.drain(timeout: timeout)
    }

    func acknowledgePasteboardWrite() {
        monitor.acknowledgeChangeCount()
    }
    
    func search(_ query: String, limit: Int? = nil, where predicate: ((ClipboardItem) -> Bool)? = nil) -> [ClipboardItem] {
        ClipboardSearchService.search(
            query,
            limit: limit,
            where: predicate,
            snapshot: searchSnapshot()
        )
    }

    func searchSnapshot() -> ClipboardSearchService.Snapshot {
        ClipboardSearchService.Snapshot(
            itemByID: itemByID,
            embeddingCache: embeddings.vectors,
            deletedIDs: deletedIDTombstones,
            store: historyStore,
            pendingUseCounts: persistence.pendingUseCounts
        )
    }

    func item(byID id: UUID) -> ClipboardItem? {
        if deletedIDTombstones.contains(id) { return nil }
        return itemByID[id]
    }

    private func resolveItemIncludingColdStorage(id: UUID) -> ClipboardItem? {
        if deletedIDTombstones.contains(id) { return nil }
        if let item = itemByID[id] { return item }
        guard var loaded = try? historyStore.loadItem(id: id) else { return nil }
        if let count = persistence.pendingUseCount(for: id) { loaded.useCount = max(count, loaded.useCount) }
        if deletedIDTombstones.contains(id) { return nil }
        historyIndex.setAdditional(loaded)
        return loaded
    }

    func item(at index: Int) -> ClipboardItem? {
        guard index >= 0 && index < items.count else { return nil }
        return items[index]
    }

    func recentItemContents(limit: Int) -> [String] {
        ClipboardHistoryQueries.recentContents(from: items, limit: limit)
    }

    func recentItems(limit: Int) -> [ClipboardItem] {
        Array(items.prefix(max(0, min(limit, items.count))))
    }

    func itemContents(sourceBundleID: String, limit: Int) -> [String] {
        ClipboardHistoryQueries.contents(from: items, sourceBundleID: sourceBundleID, limit: limit)
    }

    @Published private(set) var isExporting = false
    @Published private(set) var isImporting = false
    var isTransferringHistory: Bool { isImporting || isExporting }

    func exportHistory(_ format: HistoryExportFormat, to url: URL) async throws {
        guard !isTransferringHistory else { throw POSIXError(.EBUSY) }
        isExporting = true
        defer {
            isExporting = false
            releaseUnusedMemory()
        }
        await persistence.drainForTransfer()
        let service = DataPortService(storageDirectory: storageDirectory, historyStore: historyStore, imageStore: imageManager.imageStore)
        try await Task.detached(priority: .utility) {
            switch format {
            case .csv: try service.exportCSV(to: url)
            case .markdown: try service.exportMarkdown(to: url)
            case .backup: try service.exportBackup(to: url)
            case .compact: try service.exportCompactBackup(to: url)
            }
        }.value
    }

    func deleteItem(byID id: UUID) {
        guard let item = resolveItemIncludingColdStorage(id: id) else { return }
        deleteItem(item)
    }

    func pinItem(byID id: UUID) {
        guard let item = resolveItemIncludingColdStorage(id: id) else { return }
        togglePin(item)
    }
    
    private func enqueueOCR(for id: UUID) {
        ocrQueue?.enqueue(id)
    }

    func flushPendingWrites() {
        persistence.flushAll(items: items)
    }

    private var pendingMemoryRelease: Task<Void, Never>?

    func releaseUnusedMemory() {
        embeddings.compactIfNeeded()
        deletionsSinceMemoryRelease = 0
        pendingMemoryRelease?.cancel()
        let store = historyStore as? SQLiteHistoryStore
        pendingMemoryRelease = Task.detached(priority: .utility) {
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            store?.releaseCachedPages()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    func prepareForTermination() {
        flushPendingWrites()
        (historyStore as? SQLiteHistoryStore)?.optimizeForClose()
    }
    
    private func saveItems(immediately: Bool = false) {
        trimToLimit()
        persistence.scheduleSnapshot(items, immediately: immediately)
    }
    
    private func scheduleUsagePersist() {
        persistence.scheduleUsageSnapshot(items)
    }
    
    private func trimToLimit(afterInsertion: Bool = false) {
        if maxHistoryCount > 0 {
            let limit = max(maxHistoryCount, cachedPinnedCount)
            if items.count > limit {
                let removed = Array(items[limit...])
                let removedIDs = Set(removed.map(\.id))
                items.removeLast(removed.count)
                historyIndex.remove(removed)
                ocrQueue?.remove(ids: removedIDs)
                deletedIDTombstones.formUnion(removedIDs)
                totalStoredCount = max(0, totalStoredCount - removed.count)
                imageManager.removeImages(for: removed, keeping: items, history: historyStore, background: true)
                persistDeletedIDsIncrementally(removedIDs)
            }
            if !afterInsertion || totalStoredCount >= limit { scheduleColdTrim() }
        }
        guard afterInsertion else {
            enforceHotWindowInMemory()
            return
        }
        let capacity = max(hotWindowCount, cachedPinnedCount)
        guard items.count > capacity else { return }
        guard items.count == capacity + 1, let last = items.last, !last.isPinned else {
            enforceHotWindowInMemory()
            return
        }
        items.removeLast()
        let evicted: Set<UUID> = [last.id]
        historyIndex.remove([last])
        embeddings.remove(evicted)
        ocrQueue.remove(ids: evicted)
    }

    private func scheduleColdTrim() {
        guard maxHistoryCount > 0, !coldTrimPending else { return }
        coldTrimPending = true
        let maxUnpinned = ClipboardHistoryOrdering.maxUnpinnedCapacity(
            maxHistoryCount: maxHistoryCount,
            pinnedCount: cachedPinnedCount,
            itemCount: items.count
        )
        let store = historyStore
        Task.detached(priority: .utility) { [weak self] in
            let removed = (try? store.trimUnpinned(to: maxUnpinned)) ?? []
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.coldTrimPending = false
                if !removed.isEmpty { self.finishColdDeletions(removed) }
            }
        }
    }

    private func loadItems() {
        do {
            totalStoredCount = (try? historyStore.itemCount()) ?? 0
            items = try historyStore.loadItems(limit: hotWindowCount)
            rebuildItemIndexes()
            noteHistoryMutation()
            embeddings.warm(items, in: historyStore)
            if historyStore is SQLiteHistoryStore, !items.isEmpty { releaseUnusedMemory() }
        }
        catch { logger.error("Failed to load clipboard history: \(error.localizedDescription)") }
    }

    private func migrateOCRForExistingImages() {
        let candidateIDs = ClipboardHistoryMaintenance.ocrMigrationCandidateIDs(
            in: items,
            limit: startupOCRMigrationLimit
        )
        for id in candidateIDs {
            enqueueOCR(for: id)
        }
    }
    
    func cleanupOldItems() {
        let now = Date()
        var accountedIDs = purgeExpiredItems(now: now)
        if let cutoffDate = ClipboardHistoryMaintenance.autoCleanupCutoff(intervalDays: autoCleanupInterval, now: now) {
            let old = ClipboardHistoryMaintenance.autoCleanupCandidates(in: items, olderThan: cutoffDate)
            if !old.isEmpty {
                removeHistoryItems(old)
                accountedIDs.formUnion(old.map(\.id))
            }
            do {
                let coldOld = try historyStore.deleteUnpinnedOlderThan(cutoffDate)
                finishColdDeletions(ClipboardHistoryMaintenance.additionalStoreIDs(coldOld, excluding: accountedIDs))
            } catch {
                logger.error("Failed to delete old cold items: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    private func purgeExpiredItems(now: Date = Date()) -> Set<UUID> {
        var accountedIDs = Set<UUID>()
        let expired = ClipboardHistoryMaintenance.expiredItems(in: items, now: now)
        if !expired.isEmpty {
            removeHistoryItems(expired, wipeFirst: true)
            accountedIDs.formUnion(expired.map(\.id))
        }
        do {
            let coldExpired = try historyStore.deleteExpired(before: now)
            finishColdDeletions(ClipboardHistoryMaintenance.additionalStoreIDs(coldExpired, excluding: accountedIDs))
        } catch {
            logger.error("Failed to delete expired cold items: \(error.localizedDescription)")
        }
        return accountedIDs
    }

    private func finishColdDeletions(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if !(historyStore is SQLiteHistoryStore) { deletedIDTombstones.formUnion(ids) }
        for id in ids where itemByID[id] != nil && indexForItem(id: id) == nil {
            historyIndex.discardAdditional(id)
        }
        totalStoredCount = max(0, totalStoredCount - ids.count)
        SpotlightIndexService.shared.deindexItems(ids: ids)
        ocrQueue?.remove(ids: ids)
        embeddings.remove(ids)
        imageManager.pruneImages(keeping: items, history: historyStore)
        noteHistoryMutation()
    }

    private func loadSmartPasteEnabled() {
        if let v = prefs.loadSmartPasteEnabled() { smartPasteEnabled = v }
    }

    func mergeFetchedSyncItems(_ newItems: [ClipboardItem]) {
        guard !newItems.isEmpty else { return }
        let existingIDs = Set(items.map(\.id))
        var seenIncoming = Set<UUID>()
        let fresh = newItems.filter { item in
            seenIncoming.insert(item.id).inserted
                && !existingIDs.contains(item.id)
                && !deletedIDTombstones.contains(item.id)
                && (historyStore as? SQLiteHistoryStore)?.wasDeleted(item.id) != true
        }
        guard !fresh.isEmpty else { return }
        items = ClipboardHistoryOrdering.mergeFetched(
            existing: items,
            pinnedCount: cachedPinnedCount,
            incoming: fresh
        )
        rebuildItemIndexes()
        recomputePinnedCount()
        totalStoredCount += fresh.count
        noteHistoryMutation()
    }

    func importHistory(_ source: HistoryImportSource, from url: URL) async throws {
        guard !isTransferringHistory else { throw POSIXError(.EBUSY) }
        isImporting = true
        defer {
            isImporting = false
            releaseUnusedMemory()
        }
        await persistence.drainForTransfer()
        let service = DataPortService(storageDirectory: storageDirectory, historyStore: historyStore, imageStore: imageManager.imageStore)
        let inserted = try await Task.detached(priority: .utility) {
            try service.importAdditions(from: url, source: source)
        }.value
        let additions = inserted.filter { itemByID[$0.id] == nil && !deletedIDTombstones.contains($0.id) }
        guard !additions.isEmpty else { return }
        let merged = ClipboardHistoryOrdering.mergeMissingByPinAndTimestamp(existing: items, missing: additions)
        items = ClipboardHistoryOrdering.enforceHotWindow(merged, hotWindowCount: hotWindowCount) ?? merged
        rebuildItemIndexes()
        recomputePinnedCount()
        totalStoredCount += additions.count
        embeddings.retainOnly(Set(items.map(\.id)))
        let freshIDs = Set(additions.map(\.id))
        for item in items.prefix(ClipboardEmbeddingPolicy.startupWarmLimit) where freshIDs.contains(item.id) {
            embeddings.schedule(item, in: historyStore)
        }
        SpotlightIndexService.shared.indexItems(additions)
        noteHistoryMutation()
    }

    private func loadRules() {
        do { ruleEngine.rules = try ruleStore.loadRules() }
        catch { logger.error("Failed to load rules: \(error.localizedDescription)") }
    }
    
    func saveRules() {
        do { try ruleStore.saveRules(ruleEngine.rules) }
        catch { logger.error("Failed to save rules: \(error.localizedDescription)") }
    }
}
