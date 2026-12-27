import AppKit
import XCTest
@testable import ClipShelf

final class HistorySearchCoverageTests: XCTestCase {
    private func snapshot(
        items: [ClipboardItem], store: ClipboardHistoryStore, deleted: Set<UUID> = []
    ) -> ClipboardSearchService.Snapshot {
        .init(
            items: items, itemByID: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }),
            embeddingCache: [:], deletedIDs: deleted, store: store
        )
    }

    func testRanksAcrossHotWindowAndSQLiteWithoutLosingPayloads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cold = ClipboardItem(
            content: "BackgroundColor", rtfData: Data("rich".utf8), type: .richText,
            timestamp: .distantPast, sourceBundleID: "com.apple.Notes", sourceAppName: "Notes"
        )
        let image = ClipboardItem(
            type: .image, timestamp: .distantPast, imageFileName: "scan.png",
            ocrText: String(repeating: "文", count: 400) + "电子发票号码", sourceBundleID: "com.example.Scanner"
        )
        let filler = (0..<3_100).map { ClipboardItem(content: "unrelated \($0)") }
        let exact = ClipboardItem(content: "bgc")
        let weak = ClipboardItem(content: "b" + String(repeating: "a", count: 200) + "g c")
        let pastCap = ClipboardItem(content: "q a x a z", timestamp: Date(timeIntervalSince1970: 1000))
        do {
            let writer = SQLiteHistoryStore(storageDirectory: directory)
            try writer.saveItems(filler + [exact, weak, pastCap, cold, image])
        }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let hot = try store.loadItems(limit: 3_103)
        XCTAssertEqual(hot.last?.id, pastCap.id)
        let data = snapshot(items: hot, store: store)
        let hits = ClipboardSearchService.search("bgc", limit: 2, snapshot: data)
        XCTAssertEqual(hits.map(\.id), [exact.id, cold.id])
        XCTAssertEqual(hits.last?.rtfData, cold.rtfData)
        XCTAssertEqual(ClipboardSearchService.search("qxz", snapshot: data).map(\.id), [pastCap.id])
        XCTAssertEqual(ClipboardSearchService.search("app:notes type:rich bgc", snapshot: data).map(\.id), [cold.id])
        XCTAssertEqual(ClipboardSearchService.search("发号", snapshot: data).map(\.id), [image.id])
        let filtered = ClipboardPanelSearch.computePage(snapshot: data, query: "发号", filter: .image, visibleCount: 1)
        XCTAssertEqual(filtered.items.first?.imageFileName, image.imageFileName)
        XCTAssertFalse(filtered.hasMore)
        let imageOnly = ClipboardPanelSearch.computePage(snapshot: data, query: "", filter: .image, visibleCount: 1)
        XCTAssertEqual(imageOnly.items.map(\.id), [image.id])
        let page = ClipboardPanelSearch.computePage(snapshot: data, query: "bgc", filter: .all, visibleCount: 2)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.items, hits)
        XCTAssertEqual(ClipboardSearchService.search("bgc", snapshot: data).map(\.id), [exact.id, cold.id, weak.id])
    }

    func testSnapshotWinsOverStoredCopiesAndExcludesExpiredAndDeletedRows() {
        let store = InMemoryClipboardHistoryStore()
        let stale = ClipboardItem(content: "q x z")
        var fresh = stale
        fresh.content = "changed"
        let deleted = ClipboardItem(content: "q_x_z")
        let expired = ClipboardItem(content: "qxz", expiresAt: .distantPast)
        let valid = ClipboardItem(content: "q.x.z")
        store.seed([stale, deleted, expired, valid])
        let data = snapshot(items: [fresh, valid], store: store, deleted: [deleted.id])
        XCTAssertEqual(ClipboardSearchService.search("qxz", snapshot: data), [valid])
        XCTAssertEqual(ClipboardSearchService.search("type:text", snapshot: data), [fresh, valid])
        XCTAssertTrue(ClipboardSearchService.search("qxz", limit: 0, snapshot: data).isEmpty)
        XCTAssertTrue(ClipboardSearchService.search("qxz", limit: -1, snapshot: data).isEmpty)
    }

    func testExactHitDoesNotResurfaceAnOlderSavedVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let saved = ClipboardItem(content: "outdated")
        try store.saveItems([saved])
        var edited = saved
        edited.content = "current"
        let data = snapshot(items: [edited], store: store)
        XCTAssertTrue(ClipboardSearchService.search("outdated", limit: 1, snapshot: data).isEmpty)
        XCTAssertEqual(ClipboardSearchService.search("current", snapshot: data), [edited])
    }

    func testFilteredFullTextHitsBeyondOldOverfetchLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let cold = ClipboardItem(content: "content", timestamp: .distantPast, sourceBundleID: "wanted", sourceAppName: "Applicant")
        let filler = (0..<2_100).map { _ in ClipboardItem(content: "content", sourceAppName: "Applicant") }
        try store.saveItems(filler + [cold])
        let data = snapshot(items: Array(filler.prefix(500)), store: store)
        let filtered = ClipboardSearchService.search("Applicant", limit: 1, where: { $0.sourceBundleID == "wanted" }, snapshot: data)
        XCTAssertEqual(filtered.map(\.id), [cold.id])
    }

    @MainActor
    func testColdResultCanBeEditedPinnedAndDeleted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard(name: .init("ClipShelf.SearchTests.\(UUID())"))
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }
        let store = InMemoryClipboardHistoryStore()
        let cold = ClipboardItem(content: "q x z", timestamp: .distantPast)
        store.seed((0..<500).map { ClipboardItem(content: "item \($0)") } + [cold])
        let prefs = InMemoryAppPreferencesStore()
        prefs.hotWindowCount = 500
        let manager = ClipboardManager(
            storageDirectory: directory, startRuntimeServices: false, historyStore: store,
            imageStore: InMemoryClipboardImageStore(), preferencesStore: prefs,
            ocrService: InMemoryOCRService(), pasteboard: board
        )
        XCTAssertEqual(manager.items.count, 500)
        let hit = try XCTUnwrap(manager.search("qxz").first)
        XCTAssertFalse(manager.items.contains(hit))
        XCTAssertEqual(manager.updateItemContent(hit, newContent: "z x q")?.content, "z x q")
        XCTAssertTrue(manager.search("qxz").isEmpty)
        XCTAssertEqual(manager.search("zxq").first?.id, cold.id)
        manager.togglePin(hit)
        XCTAssertTrue(manager.items.first?.isPinned == true)
        XCTAssertEqual(manager.items.first?.content, "z x q")
        manager.deleteItem(hit)
        manager.flushPendingWrites()
        XCTAssertTrue(manager.search("zxq").isEmpty)
        XCTAssertNil(try store.loadItem(id: cold.id))
    }

    @MainActor
    func testNewQueryCancelsPendingPage() async {
        let store = InMemoryClipboardHistoryStore()
        let hot = ClipboardItem(content: "temp")
        let data = snapshot(items: [hot], store: store)
        let model = ClipboardPanelSearch()
        model.update(snapshot: data, text: "missing", filter: .all, reset: true, debounce: true) { _ in
            XCTFail("A stale search updated the page")
        }
        model.update(snapshot: data, text: "", filter: .all, reset: true) { page in
            XCTAssertEqual(page.items, [hot])
        }
        await Task.yield()
        XCTAssertEqual(model.page.items, [hot])
    }
}
