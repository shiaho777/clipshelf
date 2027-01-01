import XCTest
import SQLite3
import AppKit
@testable import ClipShelf

@MainActor
final class ClipboardManagerTests: XCTestCase {

    private var historyStore: InMemoryClipboardHistoryStore!
    private var imageStore: InMemoryClipboardImageStore!
    private var prefsStore: InMemoryAppPreferencesStore!
    private var ocrService: InMemoryOCRService!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        historyStore = InMemoryClipboardHistoryStore()
        imageStore = InMemoryClipboardImageStore()
        prefsStore = InMemoryAppPreferencesStore()
        ocrService = InMemoryOCRService()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeManager() -> ClipboardManager {
        ClipboardManager(
            storageDirectory: tempDir,
            startRuntimeServices: false,
            historyStore: historyStore,
            imageStore: imageStore,
            preferencesStore: prefsStore,
            ocrService: ocrService,
            pasteboard: NSPasteboard(name: NSPasteboard.Name("com.test.ClipboardManager.\(UUID().uuidString)"))
        )
    }

    private func waitForOCRCompletions(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 {
            if ocrService.completions.count >= count { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Timed out waiting for OCR completion", file: file, line: line)
    }

    func testHistoryMergeRetainsColdRowsAndLimitsResidentItems() async throws {
        let records = (0..<520).map { number in
            ClipboardItem(content: "archived \(number)", type: .text, timestamp: Date(timeIntervalSince1970: Double(number)))
        }
        historyStore.seed(records)
        let manager = makeManager()
        manager.hotWindowCount = 500
        let url = tempDir.appendingPathComponent("merge.csb")
        let service = DataPortService(storageDirectory: tempDir, historyStore: historyStore, imageStore: imageStore)
        let conflict = ClipboardItem(id: records[1].id, content: "different", type: .text)
        let incoming = ClipboardItem(content: "new arrival", type: .text, isPinned: true)
        try service.exportCompactBackup(to: url, items: [
            conflict, incoming, ClipboardItem(content: records[0].content, type: .text)
        ])
        try await manager.importHistory(.backup, from: url)
        XCTAssertEqual(try historyStore.itemCount(), 521)
        XCTAssertEqual(manager.items.count, 500)
        XCTAssertEqual(manager.items.first?.id, incoming.id)
        XCTAssertEqual(try historyStore.loadItem(id: records[1].id)?.content, records[1].content)
        XCTAssertTrue(manager.search("archived 0").contains { $0.id == records[0].id })
        XCTAssertFalse(manager.isTransferringHistory)
    }

    func testExportWaitsForPendingItemsAndReadsTheWholeStoredHistory() async throws {
        let manager = makeManager()
        let latest = manager.addTextItem(content: "newly entered")
        let url = tempDir.appendingPathComponent("export.csv")
        try await manager.exportHistory(.csv, to: url)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(latest.content))
        XCTAssertFalse(manager.isTransferringHistory)
    }

    private func makeTemporarySQLiteStore() -> SQLiteHistoryStore {
        let store = SQLiteHistoryStore(storageDirectory: tempDir)
        let path = store.dbURL.path
        addTeardownBlock { [weak store] in
            for _ in 0..<500 {
                if store == nil { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNil(store)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            defer { XCTAssertEqual(sqlite3_close(db), SQLITE_OK) }
            sqlite3_busy_timeout(db, 1000)
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=DELETE", nil, nil, nil), SQLITE_OK)
        }
        return store
    }

    func testColdPastesKeepOnlyCountsAndPreserveRichTextThroughFlushAndPin() async throws {
        let store = makeTemporarySQLiteStore()
        let hot = (0..<500).map { ClipboardItem(content: "recent \($0)") }
        let rich = Data(repeating: 83, count: 65_536)
        let cold = (0..<25).map {
            ClipboardItem(content: "cold \($0)", rtfData: rich, type: .richText, timestamp: .distantPast, useCount: 12)
        }
        try store.saveItems(hot + cold)
        prefsStore.hotWindowCount = 500
        let board = NSPasteboard(name: .init("ClipShelf.Cold.\(UUID())"))
        defer { board.releaseGlobally() }
        let manager = ClipboardManager(
            storageDirectory: tempDir, startRuntimeServices: false, historyStore: store,
            imageStore: imageStore, preferencesStore: prefsStore, ocrService: ocrService, pasteboard: board
        )
        for item in cold {
            XCTAssertTrue(manager.copyToClipboard(item))
            XCTAssertEqual(board.data(forType: .rtf), rich)
            XCTAssertTrue(manager.copyToClipboard(item))
        }
        let page = manager.search("cold", limit: 25)
        XCTAssertEqual(page.count, 25)
        XCTAssertTrue(page.allSatisfy { $0.useCount == 14 })
        manager.flushPendingWrites()
        XCTAssertEqual(manager.searchSnapshot().itemByID.count, 500)
        XCTAssertTrue(manager.copyToClipboard(cold[0]))
        manager.togglePin(cold[0])
        manager.flushPendingWrites()
        XCTAssertEqual(manager.items.first?.id, cold[0].id)
        XCTAssertEqual(manager.items.first?.useCount, 15)
        for item in cold {
            let row = try XCTUnwrap(store.loadItem(id: item.id))
            XCTAssertEqual(row.useCount, item.id == cold[0].id ? 15 : 14)
            XCTAssertEqual(row.rtfData, rich)
        }
        XCTAssertNotNil(manager.updateItemContent(cold[1], newContent: "archived edit"))
        manager.flushPendingWrites()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(manager.item(byID: cold[1].id))
        XCTAssertEqual(manager.search("archived edit").first?.id, cold[1].id)
    }

    func testCommittedDeletesLeaveSnapshotAndStillRejectStaleItems() async throws {
        let store = makeTemporarySQLiteStore()
        let board = NSPasteboard(name: .init("ClipShelf.Deletes.\(UUID())"))
        defer { board.releaseGlobally() }
        let manager = ClipboardManager(
            storageDirectory: tempDir, startRuntimeServices: false, historyStore: store,
            imageStore: imageStore, preferencesStore: prefsStore, ocrService: ocrService, pasteboard: board
        )
        let stale = manager.addTextItem(content: "repeat")
        let replacement = manager.addTextItem(content: "repeat")
        XCTAssertTrue(manager.searchSnapshot().deletedIDs.contains(stale.id))
        manager.flushPendingWrites()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(manager.searchSnapshot().deletedIDs.isEmpty)
        XCTAssertFalse(try store.upsertItem(stale))
        manager.mergeFetchedSyncItems([stale])
        XCTAssertEqual(manager.items.map(\.id), [replacement.id])
        XCTAssertEqual(manager.search("repeat").map(\.id), [replacement.id])
        manager.clearAll()
        XCTAssertTrue(manager.searchSnapshot().deletedIDs.isEmpty)
        XCTAssertFalse(try store.saveItems([stale, replacement]))
    }

    func testSearchLookupStoresOnlyPositionsAndKeepsPreviousVersions() throws {
        let manager = makeManager()
        let pin = manager.addTextItem(content: "pin", autoPin: true)
        let original = manager.addTextItem(content: "original")
        let more = (0..<70).map { manager.addTextItem(content: "later \($0)") }
        let before = manager.searchSnapshot()
        XCTAssertTrue(before.itemByID.additional.isEmpty)
        XCTAssertEqual(before.itemByID.offsets.count, before.items.count)
        XCTAssertEqual(before.itemByID[pin.id], pin)
        XCTAssertEqual(before.itemByID[original.id], original)
        XCTAssertNotNil(manager.updateItemContent(original, newContent: "updated"))
        manager.deleteItem(more[69])
        manager.deleteItem(more[50])
        manager.addTextItem(content: "original")
        XCTAssertEqual(manager.item(byID: original.id)?.content, "updated")
        XCTAssertEqual(before.itemByID[original.id], original)
        XCTAssertEqual(before.itemByID[more[50].id], more[50])
        manager.togglePin(original)
        let after = manager.searchSnapshot()
        XCTAssertNil(after.itemByID[more[50].id])
        XCTAssertTrue(after.itemByID.additional.isEmpty)
        for (position, item) in after.items.enumerated() {
            XCTAssertEqual(after.itemByID.index(for: item.id), position)
            XCTAssertEqual(after.itemByID[item.id], item)
        }
    }

    func testMixedPinnedAndRecentChangesPreserveIndexAndUseCounts() throws {
        let manager = makeManager()
        let pin = manager.addTextItem(content: "fixed", autoPin: true)
        let entries = (0..<48).map { manager.addTextItem(content: "item \($0)") }
        var expected = [pin.id] + entries.reversed().map(\.id)
        for position in [1, 27, 2, 43, 0, 19, 3, 11] {
            let target = try XCTUnwrap(manager.item(at: position))
            manager.deleteItem(target)
            expected.remove(at: position)
            XCTAssertNil(manager.item(byID: target.id))
            XCTAssertEqual(manager.items.map(\.id), expected)
            let repeated = try XCTUnwrap(manager.item(at: 5))
            let fresh = manager.addTextItem(content: repeated.content)
            expected.remove(at: 5)
            expected.insert(fresh.id, at: expected.first == pin.id ? 1 : 0)
            XCTAssertNil(manager.item(byID: repeated.id))
            XCTAssertEqual(manager.items.map(\.id), expected)
        }
        for item in manager.items {
            XCTAssertTrue(manager.copyToClipboard(item))
            XCTAssertEqual(manager.item(byID: item.id)?.useCount, 1)
        }
        XCTAssertEqual(manager.items.map(\.useCount), Array(repeating: 1, count: expected.count))
    }

    func testFullHistoryDropsOnlyTheOldestUnpinnedAndMaintainsCount() throws {
        prefsStore.maxHistoryCount = 10
        let manager = makeManager()
        let pin = manager.addTextItem(content: "pin", autoPin: true)
        let recent = (0..<70).map { manager.addTextItem(content: "number \($0)") }
        manager.flushPendingWrites()
        XCTAssertEqual(manager.items.map(\.id), [pin.id] + recent.suffix(9).reversed().map(\.id))
        XCTAssertEqual(manager.totalStoredCount, 10)
        XCTAssertEqual(try historyStore.itemCount(), 10)
        XCTAssertNil(manager.item(byID: recent[0].id))
    }

    func testAddTextItem() {
        let mgr = makeManager()
        mgr.addTextItem(content: "hello")
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items.first?.content, "hello")
        XCTAssertEqual(mgr.items.first?.type, .text)
    }

    func testIncrementalHotWindowKeepsPinsAndColdRowsAndUpdatesLookups() throws {
        let now = Date()
        let pinned = ClipboardItem(content: "pin", isPinned: true)
        let seed = (1...499).map { ClipboardItem(content: "old-\($0)", timestamp: now.addingTimeInterval(-Double($0))) }
        historyStore.seed([pinned] + seed)
        prefsStore.hotWindowCount = 500
        let mgr = makeManager()
        let recent = mgr.addTextItem(content: "recent")
        XCTAssertNil(mgr.item(byID: seed[498].id))
        XCTAssertEqual(mgr.items[0].id, pinned.id)
        XCTAssertEqual(mgr.items[1].id, recent.id)
        mgr.copyToClipboard(recent)
        mgr.addTextItem(content: "later")
        XCTAssertEqual(mgr.item(byID: recent.id)?.useCount, 1)
        let replacement = mgr.addTextItem(content: "old-499")
        let duplicate = mgr.addTextItem(content: "later")
        let newPin = mgr.addTextItem(content: "new pin", autoPin: true)
        XCTAssertEqual(mgr.items.count, 500)
        XCTAssertEqual(mgr.items.prefix(2).map(\.id), [newPin.id, pinned.id])
        XCTAssertEqual(mgr.items.filter { $0.content == "later" }.map(\.id), [duplicate.id])
        XCTAssertEqual(mgr.items.first { $0.content == "old-499" }?.id, replacement.id)
        mgr.deleteItem(seed[10])
        mgr.flushPendingWrites()
        XCTAssertNil(try historyStore.loadItem(id: seed[10].id))
        XCTAssertEqual(try historyStore.loadItem(id: seed[498].id)?.content, "old-499")
        XCTAssertEqual(try historyStore.loadItem(id: recent.id)?.useCount, 1)
        XCTAssertEqual(try historyStore.itemCount(), 503)
    }

    func testAddTextItemDedup() {
        let mgr = makeManager()
        mgr.addTextItem(content: "hello")
        mgr.addTextItem(content: "hello")
        XCTAssertEqual(mgr.items.count, 1, "Duplicate text should be deduplicated")
    }

    func testAddTextItemPinnedNotDeduped() {
        let mgr = makeManager()
        mgr.addTextItem(content: "hello")
        mgr.togglePin(mgr.items[0])
        mgr.addTextItem(content: "hello")
        XCTAssertEqual(mgr.items.count, 2, "Pinned item should not be removed by dedup")
        XCTAssertTrue(mgr.items[0].isPinned)
    }

    func testCopyAfterMultipleHeadInsertsUpdatesOriginalItem() {
        historyStore.seed([
            ClipboardItem(content: "old 0", type: .text),
            ClipboardItem(content: "old 1", type: .text),
            ClipboardItem(content: "old 2", type: .text)
        ])
        let mgr = makeManager()
        let target = mgr.items[2]

        for value in 0..<10 {
            mgr.addTextItem(content: "fresh \(value)")
        }

        mgr.copyToClipboard(target)

        XCTAssertEqual(mgr.item(byID: target.id)?.useCount, 1)
    }

    func testDeleteAfterMultipleHeadInsertsRemovesOriginalItem() {
        historyStore.seed([
            ClipboardItem(content: "old 0", type: .text),
            ClipboardItem(content: "old 1", type: .text),
            ClipboardItem(content: "old 2", type: .text)
        ])
        let mgr = makeManager()
        let target = mgr.items[1]

        for value in 0..<10 {
            mgr.addTextItem(content: "fresh \(value)")
        }

        mgr.deleteItem(target)

        XCTAssertNil(mgr.item(byID: target.id))
        XCTAssertFalse(mgr.items.contains { $0.id == target.id })
    }

    func testDedupAfterMultipleHeadInsertsRemovesOriginalItem() {
        historyStore.seed([
            ClipboardItem(content: "duplicate", type: .text),
            ClipboardItem(content: "old 1", type: .text),
            ClipboardItem(content: "old 2", type: .text)
        ])
        let mgr = makeManager()
        guard let original = mgr.items.first(where: { $0.content == "duplicate" }) else {
            XCTFail("seeded 'duplicate' item must be present")
            return
        }
        let originalID = original.id

        for value in 0..<10 {
            mgr.addTextItem(content: "fresh \(value)")
        }
        mgr.addTextItem(content: "duplicate")

        XCTAssertNil(mgr.item(byID: originalID))
        XCTAssertEqual(mgr.items.filter { $0.content == "duplicate" }.count, 1)
        XCTAssertEqual(mgr.items.first?.content, "duplicate")
    }

    func testDuplicateIndexPromotesRemainingIDsAndClearsBothStores() {
        var index = ClipboardDuplicateIndex<String>()
        let first = UUID(), second = UUID(), third = UUID(), fourth = UUID()
        for id in [first, second, third, first, second] {
            index.insert(id, for: "same")
        }
        index.insert(fourth, for: "other")
        XCTAssertEqual(index["same"], [first, second, third])
        index.remove(second, for: "same")
        index.remove(fourth, for: "same")
        XCTAssertEqual(index["same"], [first, third])
        index.remove(first, for: "same")
        XCTAssertEqual(index["same"], [third])
        index.remove(third, for: "same")
        XCTAssertNil(index["same"])
        XCTAssertEqual(index["other"], [fourth])
        index.insert(second, for: "other")
        index.reset(for: 0)
        index.insert(first, for: "other")
        XCTAssertEqual(index["other"], [first])
    }

    func testMediumClipboardPayloadsKeepExactBytesAndPersistenceIdentity() throws {
        let text = String(repeating: "周会 cafe\u{301} 👩🏽‍💻\r\n", count: 72)
        let rtf = Data(String(repeating: "{\\b text}\\par\n", count: 128).utf8)
        let item = ClipboardItem(content: text, rtfData: rtf, type: .richText)
        XCTAssertLessThan(text.utf8.count, 4096)
        XCTAssertLessThan(rtf.count, 4096)
        XCTAssertLessThan(item.text.storedByteCount, text.utf8.count / 2)
        XCTAssertLessThan(item.storedRTFByteCount, rtf.count / 2)
        XCTAssertEqual(Array(item.content.utf8), Array(text.utf8))
        XCTAssertEqual(item.rtfData, rtf)
        var image = ClipboardItem(type: .image, ocrText: text)
        let plain = ClipboardItem(id: image.id, type: .image, timestamp: image.timestamp, ocrText: text, compactText: false)
        XCTAssertLessThan(try XCTUnwrap(image.ocrPayload).storedByteCount, text.utf8.count / 2)
        XCTAssertEqual(image, plain)
        XCTAssertEqual(SQLiteHistoryStore.persistenceFingerprint(of: image), SQLiteHistoryStore.persistenceFingerprint(of: plain))
        let restored = try JSONDecoder().decode(ClipboardItem.self, from: JSONEncoder().encode(image))
        XCTAssertEqual(Array(try XCTUnwrap(restored.recognizedText).utf8), Array(text.utf8))
        image.ocrText = nil
        XCTAssertNil(image.ocrPayload)
        image.ocrText = ""
        XCTAssertEqual(image.ocrText, "")
        XCTAssertNil(image.recognizedText)
    }

    func testLargeClipboardPayloadsKeepTheirExactBytesAcrossCopiesAndEdits() throws {
        let text = String(repeating: "e\u{301} 中文 👩🏽‍💻\r\n", count: 4096)
        let rtf = Data(String(repeating: "{\\b formatted text}\\par\n", count: 4096).utf8)
        let item = ClipboardItem(content: text, rtfData: rtf, type: .richText)
        XCTAssertLessThan(item.text.storedByteCount, text.utf8.count / 4)
        XCTAssertLessThan(item.storedRTFByteCount, rtf.count / 4)
        let encoded = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(ClipboardItem.self, from: encoded)
        XCTAssertEqual(Array(restored.content.utf8), Array(text.utf8))
        XCTAssertEqual(restored.rtfData, rtf)
        XCTAssertEqual(item, restored)
        var edited = item
        edited.content = "replacement"
        edited.rtfData = nil
        XCTAssertEqual(edited.content, "replacement")
        XCTAssertNil(edited.rtfData)
        XCTAssertEqual(item.content, text)
        XCTAssertEqual(item.rtfData, rtf)
    }

    func testRichTextFallbackForUncompressibleAndEmptyData() {
        var bytes = Data(count: 65536)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        var item = ClipboardItem(content: "sample", rtfData: bytes, type: .richText)
        XCTAssertEqual(item.storedRTFByteCount, bytes.count)
        XCTAssertEqual(item.rtfData, bytes)
        item.rtfData = Data()
        XCTAssertEqual(item.rtfData, Data())
        item.rtfData = nil
        XCTAssertNil(item.rtfData)
    }

    func testLargeTextLookupPreservesUnicodeEqualityAndPinnedCopies() throws {
        let manager = makeManager()
        let text = String(repeating: "cafe\u{301} clipboard ", count: 2000)
        let equivalent = text.precomposedStringWithCanonicalMapping
        XCTAssertEqual(ClipboardText(text), ClipboardText(equivalent, compact: false))
        XCTAssertEqual(ClipboardText(text).hashValue, ClipboardText(equivalent, compact: false).hashValue)
        let pin = manager.addTextItem(content: text, autoPin: true)
        let old = manager.addTextItem(content: text)
        let new = manager.addTextItem(content: equivalent)
        XCTAssertNil(manager.item(byID: old.id))
        XCTAssertEqual(manager.items.map(\.id), [pin.id, new.id])
        XCTAssertEqual(Set(manager.search("clipboard").map(\.id)), [pin.id, new.id])
        let edited = try XCTUnwrap(manager.updateItemContent(new, newContent: "changed"))
        XCTAssertEqual(edited.content, "changed")
        XCTAssertEqual(manager.search("clipboard").map(\.id), [pin.id])
    }

    func testAddRichTextItem() {
        let mgr = makeManager()
        let rtf = "rtf data".data(using: .utf8)!
        mgr.addRichTextItem(content: "styled", rtfData: rtf)
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items.first?.type, .richText)
        XCTAssertEqual(mgr.items.first?.rtfData, rtf)
    }

    func testAddRichTextItemDedup() {
        let mgr = makeManager()
        let rtf1 = "v1".data(using: .utf8)!
        let rtf2 = "v2".data(using: .utf8)!
        mgr.addRichTextItem(content: "text", rtfData: rtf1)
        mgr.addRichTextItem(content: "text", rtfData: rtf2)
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items.first?.rtfData, rtf2, "Newer RTF data should replace older")
    }

    func testAddImageItem() {
        let mgr = makeManager()
        let data = Data(repeating: 0xAB, count: 64)
        mgr.addImageItem(imageData: data)
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items.first?.type, .image)
        XCTAssertNotNil(mgr.items.first?.imageHash)
        XCTAssertNotNil(mgr.items.first?.imageFileName)
        XCTAssertEqual(imageStore.storage.count, 1)
    }

    func testAddImageItemDedup() {
        let mgr = makeManager()
        let data = Data(repeating: 0xCD, count: 64)
        mgr.addImageItem(imageData: data)
        mgr.addImageItem(imageData: data)
        XCTAssertEqual(mgr.items.count, 1, "Same image hash should be deduplicated")
    }

    func testOCRRecordsEmptySuccessAndRetriesFailures() async throws {
        ocrService.holdCompletions = true
        let mgr = makeManager()
        let empty = mgr.addImageItem(imageData: Data(repeating: 5, count: 8))
        let failed = mgr.addImageItem(imageData: Data(repeating: 7, count: 8))
        await waitForOCRCompletions(1)
        ocrService.resultToReturn = ""
        ocrService.completeNext()
        await waitForOCRCompletions(1)
        ocrService.resultToReturn = nil
        ocrService.completeNext()
        mgr.flushPendingWrites()
        XCTAssertNil(mgr.item(byID: empty.id)?.recognizedText)
        let saved = try historyStore.loadItems()
        XCTAssertEqual(saved.first { $0.id == empty.id }?.ocrText, "")
        XCTAssertEqual(ClipboardHistoryMaintenance.ocrMigrationCandidateIDs(in: saved, limit: 24), [failed.id])
    }

    func testOCRQueueDepthIsBoundedForImageBursts() {
        ocrService.holdCompletions = true
        let mgr = makeManager()

        for value in 0..<100 {
            mgr.addImageItem(imageData: Data(repeating: UInt8(value), count: 64))
        }

        XCTAssertLessThanOrEqual(mgr.pendingOCRQueueDepth, 64)
        ocrService.completeAll()
    }

    func testDeletingQueuedOCRItemDoesNotSkipNextQueuedItem() async {
        ocrService.holdCompletions = true
        ocrService.resultToReturn = "recognized"
        let mgr = makeManager()

        mgr.addImageItem(imageData: Data(repeating: 1, count: 64))
        mgr.addImageItem(imageData: Data(repeating: 2, count: 64))
        mgr.addImageItem(imageData: Data(repeating: 3, count: 64))
        let queuedToDelete = mgr.items[1]
        let nextQueued = mgr.items[0]

        await waitForOCRCompletions(1)
        mgr.deleteItem(queuedToDelete)
        ocrService.completeNext()
        await waitForOCRCompletions(1)
        ocrService.completeNext()

        XCTAssertEqual(mgr.item(byID: nextQueued.id)?.ocrText, "recognized")
    }

    func testTogglePin() {
        let mgr = makeManager()
        mgr.addTextItem(content: "a")
        mgr.addTextItem(content: "b")
        let itemB = mgr.items.first!
        mgr.togglePin(itemB)
        XCTAssertTrue(mgr.items[0].isPinned, "Pinned item should be at top")
        XCTAssertEqual(mgr.items[0].content, "b")
    }

    func testUnpin() {
        let mgr = makeManager()
        mgr.addTextItem(content: "a")
        mgr.togglePin(mgr.items[0])
        XCTAssertTrue(mgr.items[0].isPinned)
        mgr.togglePin(mgr.items[0])
        XCTAssertFalse(mgr.items[0].isPinned)
    }

    func testDeleteItem() {
        let mgr = makeManager()
        mgr.addTextItem(content: "hello")
        let item = mgr.items[0]
        mgr.deleteItem(item)
        XCTAssertTrue(mgr.items.isEmpty)
    }

    func testDeleteImageItemCleansUpFile() {
        let mgr = makeManager()
        let data = Data(repeating: 0xEF, count: 64)
        mgr.addImageItem(imageData: data)
        let item = mgr.items[0]
        let fileName = item.imageFileName!
        mgr.deleteItem(item)
        XCTAssertTrue(mgr.items.isEmpty)
        XCTAssertTrue(imageStore.deletedFileNames.contains(fileName))
    }

    func testClearAllKeepsPinned() {
        let mgr = makeManager()
        mgr.addTextItem(content: "keep")
        mgr.addTextItem(content: "remove")
        mgr.togglePin(mgr.items.first(where: { $0.content == "keep" })!)
        mgr.clearAll()
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items[0].content, "keep")
        XCTAssertTrue(mgr.items[0].isPinned)
    }

    func testClearAllEmpty() {
        let mgr = makeManager()
        mgr.clearAll()
        XCTAssertTrue(mgr.items.isEmpty)
    }

    func testTrimToLimit() {
        prefsStore.maxHistoryCount = 3
        let mgr = makeManager()
        for i in 1...5 {
            mgr.addTextItem(content: "item \(i)")
        }
        XCTAssertEqual(mgr.items.count, 3)
        XCTAssertEqual(mgr.items[0].content, "item 5")
        XCTAssertEqual(mgr.items[2].content, "item 3")
    }

    func testTrimToLimitPreservesPinned() {
        prefsStore.maxHistoryCount = 2
        let mgr = makeManager()
        mgr.addTextItem(content: "old")
        mgr.togglePin(mgr.items[0])
        mgr.addTextItem(content: "mid")
        mgr.addTextItem(content: "new")
        XCTAssertEqual(mgr.items.count, 2)
        XCTAssertTrue(mgr.items[0].isPinned)
        XCTAssertEqual(mgr.items[1].content, "new")
    }

    func testCleanupOldItems() {
        let mgr = makeManager()
        let oldItem = ClipboardItem(content: "old", type: .text, timestamp: Date().addingTimeInterval(-8 * 86400))
        let newItem = ClipboardItem(content: "new", type: .text)
        mgr.items = [newItem, oldItem]
        mgr.autoCleanupInterval = 7
        mgr.cleanupOldItems()
        XCTAssertEqual(mgr.items.count, 1)
        XCTAssertEqual(mgr.items[0].content, "new")
    }

    func testCleanupOldItemsSkipsPinned() {
        let mgr = makeManager()
        let oldPinned = ClipboardItem(content: "pinned", type: .text, timestamp: Date().addingTimeInterval(-30 * 86400), isPinned: true)
        mgr.items = [oldPinned]
        mgr.autoCleanupInterval = 7
        mgr.cleanupOldItems()
        XCTAssertEqual(mgr.items.count, 1)
    }

    func testMergeFetchedSyncItemsPreservesPinnedAndTimestampOrder() {
        let now = Date()
        historyStore.seed([
            ClipboardItem(content: "pinned old", type: .text, timestamp: now.addingTimeInterval(-30), isPinned: true),
            ClipboardItem(content: "unpinned newest", type: .text, timestamp: now.addingTimeInterval(-10)),
            ClipboardItem(content: "unpinned old", type: .text, timestamp: now.addingTimeInterval(-40))
        ])
        let mgr = makeManager()

        mgr.mergeFetchedSyncItems([
            ClipboardItem(content: "pinned new", type: .text, timestamp: now.addingTimeInterval(-5), isPinned: true),
            ClipboardItem(content: "unpinned middle", type: .text, timestamp: now.addingTimeInterval(-20))
        ])

        XCTAssertEqual(mgr.items.map(\.content), [
            "pinned new",
            "pinned old",
            "unpinned newest",
            "unpinned middle",
            "unpinned old"
        ])
    }

    func testSearchSingleKeyword() {
        let mgr = makeManager()
        mgr.addTextItem(content: "Hello World")
        mgr.addTextItem(content: "Goodbye")
        let results = mgr.search("hello")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].content, "Hello World")
    }

    func testSearchMultipleKeywords() {
        let mgr = makeManager()
        mgr.addTextItem(content: "Swift programming language")
        mgr.addTextItem(content: "Swift bird")
        let results = mgr.search("swift programming")
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results[0].content.contains("programming"))
    }

    func testSearchEmptyQuery() {
        let mgr = makeManager()
        mgr.addTextItem(content: "hello")
        let results = mgr.search("")
        XCTAssertEqual(results.count, mgr.items.count)
    }

    func testSearchCaseInsensitive() {
        let mgr = makeManager()
        mgr.addTextItem(content: "UPPERCASE text")
        let results = mgr.search("uppercase")
        XCTAssertEqual(results.count, 1)
    }

    func testRecentAndSourceLimitedContentHelpers() {
        let mgr = makeManager()
        mgr.addTextItem(content: "notes old", sourceBundleID: "com.apple.Notes")
        mgr.addTextItem(content: "safari", sourceBundleID: "com.apple.Safari")
        mgr.addTextItem(content: "notes new", sourceBundleID: "com.apple.Notes")

        XCTAssertEqual(mgr.recentItemContents(limit: 2), ["notes new", "safari"])
        XCTAssertEqual(mgr.itemContents(sourceBundleID: "com.apple.Notes", limit: 1), ["notes new"])
        XCTAssertEqual(mgr.item(at: 1)?.content, "safari")
    }

    func testFileURLItemParsesPaths() {
        let paths = ["/tmp/a.txt", "/tmp/b.txt"]
        let item = ClipboardItem(
            content: String(data: try! JSONEncoder().encode(paths), encoding: .utf8)!,
            type: .fileURL
        )
        XCTAssertEqual(item.filePaths, paths)
    }

    func testCopyToClipboardIncrementsUseCount() {
        let mgr = makeManager()
        mgr.addTextItem(content: "test")
        XCTAssertEqual(mgr.items[0].useCount, 0)
        mgr.copyToClipboard(mgr.items[0])
        XCTAssertEqual(mgr.items[0].useCount, 1)
        mgr.copyToClipboard(mgr.items[0])
        XCTAssertEqual(mgr.items[0].useCount, 2)
    }

    func testSaveCalledOnAdd() {
        let mgr = makeManager()
        let initialCount = historyStore.saveCallCount
        mgr.addTextItem(content: "test")
        let expectation = expectation(description: "persist")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { expectation.fulfill() }
        wait(for: [expectation], timeout: 2)
        XCTAssertGreaterThan(historyStore.saveCallCount, initialCount)
    }


    func testHotWindowLimitsMemoryItems() {
        prefsStore.hotWindowCount = 500
        let seeded = (0..<1_200).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: Date().addingTimeInterval(TimeInterval(-i)))
        }
        historyStore.seed(seeded)
        let mgr = makeManager()
        XCTAssertEqual(mgr.hotWindowCount, 500)
        XCTAssertLessThanOrEqual(mgr.items.count, 500)
        XCTAssertEqual(mgr.totalStoredCount, 1_200)
    }

    func testHotWindowExpandLoadsMoreFromStore() {
        prefsStore.hotWindowCount = 500
        let seeded = (0..<1_200).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: Date().addingTimeInterval(TimeInterval(-i)))
        }
        historyStore.seed(seeded)
        let mgr = makeManager()
        XCTAssertEqual(mgr.items.count, 500)
        mgr.hotWindowCount = 1_000
        XCTAssertEqual(mgr.items.count, 1_000)
        XCTAssertEqual(mgr.totalStoredCount, 1_200)
    }

    func testHotWindowShrinkDropsColdMemoryOnly() {
        prefsStore.hotWindowCount = 1_000
        let seeded = (0..<1_200).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: Date().addingTimeInterval(TimeInterval(-i)))
        }
        historyStore.seed(seeded)
        let mgr = makeManager()
        XCTAssertEqual(mgr.items.count, 1_000)
        mgr.hotWindowCount = 500
        XCTAssertEqual(mgr.items.count, 500)
        XCTAssertEqual(try historyStore.itemCount(), 1_200)
    }

    func testHotWindowKeepsPinnedWhenShrinking() {
        prefsStore.hotWindowCount = 1_000
        let pinned = ClipboardItem(content: "keep-pin", type: .text, timestamp: Date().addingTimeInterval(-10_000), isPinned: true)
        let seeded = [pinned] + (0..<800).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: Date().addingTimeInterval(TimeInterval(-i)))
        }
        historyStore.seed(seeded)
        let mgr = makeManager()
        mgr.hotWindowCount = 500
        XCTAssertTrue(mgr.items.contains(where: { $0.content == "keep-pin" && $0.isPinned }))
        XCTAssertLessThanOrEqual(mgr.items.count, 500)
    }

    func testCleanupExpiredColdItems() {
        prefsStore.hotWindowCount = 500
        let now = Date()
        let hot = ClipboardItem(content: "hot", type: .text, timestamp: now)
        let coldExpired = ClipboardItem(
            content: "cold-expired",
            type: .text,
            timestamp: now.addingTimeInterval(-100_000),
            expiresAt: now.addingTimeInterval(-1)
        )
        let seeded = [hot] + (0..<600).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: now.addingTimeInterval(TimeInterval(-i - 1)))
        } + [coldExpired]
        historyStore.seed(seeded)
        let mgr = makeManager()
        mgr.cleanupOldItems()
        XCTAssertFalse(mgr.items.contains(where: { $0.content == "cold-expired" }))
        XCTAssertNil(try historyStore.loadItem(id: coldExpired.id))
        XCTAssertEqual(try historyStore.itemCount(), seeded.count - 1)
        XCTAssertEqual(mgr.totalStoredCount, seeded.count - 1)
    }

    func testCleanupAutoDeletesColdOlderThanInterval() {
        prefsStore.hotWindowCount = 500
        prefsStore.autoCleanupInterval = 7
        let now = Date()
        let hot = ClipboardItem(content: "hot", type: .text, timestamp: now)
        let coldOld = ClipboardItem(
            content: "cold-old",
            type: .text,
            timestamp: now.addingTimeInterval(-30 * 86400)
        )
        let seeded = [hot] + (0..<600).map { i in
            ClipboardItem(content: "seed \(i)", type: .text, timestamp: now.addingTimeInterval(TimeInterval(-i - 1)))
        } + [coldOld]
        historyStore.seed(seeded)
        let mgr = makeManager()
        mgr.cleanupOldItems()
        XCTAssertEqual(mgr.autoCleanupInterval, 7)
        XCTAssertNil(try historyStore.loadItem(id: coldOld.id))
        XCTAssertEqual(try historyStore.itemCount(), seeded.count - 1)
        XCTAssertEqual(mgr.totalStoredCount, seeded.count - 1)
    }

    func testTrimToLimitRemovesOldestUnpinned() {
        let mgr = makeManager()
        mgr.maxHistoryCount = 3
        mgr.addTextItem(content: "1")
        mgr.addTextItem(content: "2")
        mgr.addTextItem(content: "3")
        mgr.addTextItem(content: "4")
        XCTAssertEqual(mgr.items.count, 3)
        XCTAssertEqual(mgr.items.map(\.content), ["4", "3", "2"])
        mgr.flushPendingWrites()
        XCTAssertEqual(try historyStore.itemCount(), 3)
    }

    func testTrimToLimitKeepsPinnedBeyondUnpinnedBudget() {
        let mgr = makeManager()
        mgr.maxHistoryCount = 2
        mgr.addTextItem(content: "keep", autoPin: true)
        mgr.addTextItem(content: "a")
        mgr.addTextItem(content: "b")
        XCTAssertTrue(mgr.items.contains(where: { $0.content == "keep" && $0.isPinned }))
        XCTAssertEqual(mgr.items.filter { !$0.isPinned }.count, 1)
        XCTAssertLessThanOrEqual(mgr.items.count, 2)
    }
}
