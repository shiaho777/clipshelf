import AppKit
import SQLite3
import XCTest
@testable import ClipShelf

final class HistorySearchCoverageTests: XCTestCase {
    private func snapshot(
        items: [ClipboardItem], store: ClipboardHistoryStore, deleted: Set<UUID> = []
    ) -> ClipboardSearchService.Snapshot {
        .init(
            itemByID: ClipboardItemLookup(
                items: items, offsets: Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) }),
                headShift: 0, additional: [:]
            ),
            embeddingCache: [:], deletedIDs: deleted, store: store
        )
    }

    func testPanelBacksOffForBroadOrExpensiveQueries() {
        XCTAssertEqual(ClipboardPanelSearch.delay(for: "海边", count: 1000, previous: .zero), .milliseconds(60))
        XCTAssertEqual(ClipboardPanelSearch.delay(for: "海", count: 1000, previous: .zero), .milliseconds(150))
        XCTAssertEqual(ClipboardPanelSearch.delay(for: "海边", count: 2001, previous: .zero), .milliseconds(150))
        XCTAssertEqual(ClipboardPanelSearch.delay(for: "海边", count: 10, previous: .milliseconds(80)), .milliseconds(150))
    }

    @MainActor
    func testRowRevisionChangesWhenTextChangesWithoutChangingID() {
        var row = ClipboardItem(content: "before")
        let model = ClipboardPanelSearch(initialItems: [row])
        let previous = model.page.revision
        row.content = "after"
        model.update(snapshot: snapshot(items: [row], store: InMemoryClipboardHistoryStore()),
                     text: "", filter: .all) { page in
            XCTAssertNotEqual(page.revision, previous)
            XCTAssertEqual(page.items.first?.content, "after")
        }
    }

    func testSourceFilterUsesBundleIdentityEvenIfApplicationNamesChange() throws {
        XCTAssertNil(FilterType.currentApp(bundleID: nil, name: "App"))
        XCTAssertNil(FilterType.currentApp(bundleID: "", name: "App"))
        let app = try XCTUnwrap(FilterType.currentApp(bundleID: "sample.app", name: ""))
        XCTAssertEqual(app.key, "sample.app")
        XCTAssertEqual(app.sourceID, FilterType.currentApp(bundleID: "sample.app", name: "App")?.sourceID)
        XCTAssertTrue(app.matches(ClipboardItem(content: "first", sourceBundleID: "sample.app", sourceAppName: "Renamed")))
        XCTAssertFalse(app.matches(ClipboardItem(content: "second", sourceBundleID: "other.app", sourceAppName: "App")))
    }

    @MainActor
    func testSearchShortcutsPreserveTypingAndUseOnlyAssignedCommands() throws {
        let handler = KeyboardHandlerView()
        var actions: [String] = []
        handler.onArrowPressed = { actions.append("move\($0)") }
        handler.onEnterPressed = { actions.append($0 ? "plain" : "copy") }
        handler.onSpacePressed = { actions.append("preview") }
        handler.onEditPressed = { actions.append("edit") }
        func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code
            ))
        }

        for key: UInt16 in [18, 49, 14, 48] {
            XCTAssertFalse(try handler.handleShortcut(event(key), editing: true))
        }
        XCTAssertFalse(try handler.handleShortcut(event(125, .option), editing: true))
        XCTAssertTrue(try handler.handleShortcut(event(125, .function), editing: true))
        XCTAssertTrue(try handler.handleShortcut(event(36, .shift), editing: true))
        XCTAssertTrue(try handler.handleShortcut(event(36), editing: true))
        for key: UInt16 in [18, 19, 20, 21, 23, 22, 26, 28, 25] {
            XCTAssertFalse(try handler.handleShortcut(event(key, .command), editing: true))
            XCTAssertFalse(try handler.handleShortcut(event(key, .command), editing: false))
        }
        XCTAssertTrue(try handler.handleShortcut(event(49), editing: false))
        XCTAssertEqual(actions, ["move1", "plain", "copy", "preview"])
    }

    @MainActor
    func testPanelDetachesKeyboardHandlerWhenSwitchingToSettings() {
        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.disposeClipboardPanel() }
        let handler = KeyboardHandlerView()
        panel.contentView?.addSubview(handler)
        XCTAssertTrue(panel.shortcuts === handler)
        handler.removeFromSuperview()
        XCTAssertNil(panel.shortcuts)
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
        XCTAssertEqual(page.highlighter?.matchedIndices(in: cold.displayText), [0, 4, 10])
        let scoped = ClipboardPanelSearch.computePage(
            snapshot: data, query: "app:notes type:rich bgc", filter: .all, visibleCount: 2
        )
        XCTAssertEqual(scoped.highlighter?.matchedIndices(in: cold.displayText), [0, 4, 10])
        XCTAssertNil(imageOnly.highlighter)
        XCTAssertEqual(ClipboardSearchService.search("bgc", snapshot: data).map(\.id), [exact.id, cold.id, weak.id])
    }

    @MainActor
    func testPanelDefersColdRichTextAndCopiesAndDragsOutliveTheReadSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard(name: .init("ClipShelf.Panel.\(UUID())"))
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let bytes = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0) })
        let rows = (0..<23).map { ClipboardItem(content: "formatted \($0)", rtfData: bytes, type: .richText) }
        try store.saveItems(rows)
        let data = snapshot(items: [], store: store)
        let provider: NSItemProvider
        do {
            let page = ClipboardPanelSearch.computePage(snapshot: data, query: "formatted", filter: .all, visibleCount: 20)
            XCTAssertTrue(page.hasMore)
            XCTAssertEqual(page.items.count, 20)
            XCTAssertTrue(page.items.allSatisfy { $0.hasDeferredRichText && $0.storedRTFByteCount == 0 })
            var edited = try XCTUnwrap(page.items.first)
            edited.content = "changed"
            edited.rtfData = Data([14, 22])
            XCTAssertTrue(try store.upsertItem(edited))
            let selected = page.items[1]
            XCTAssertTrue(try store.deleteItems(ids: [selected.id]))
            XCTAssertEqual(page.items.first?.rtfData, bytes)
            XCTAssertEqual(try store.loadItem(id: edited.id)?.rtfData, edited.rtfData)
            XCTAssertNil(try store.loadItem(id: selected.id))
            let result = ClipboardPasteboardWriter.write(
                item: selected, to: board, asPlainText: false, imagePayload: nil
            )
            XCTAssertTrue(result.didWrite)
            XCTAssertEqual(board.string(forType: .string), selected.content)
            provider = ClipboardItemDrag(
                item: selected, image: nil, imageURL: nil, filePaths: [], isUnlocked: true, onReorder: nil
            ).makeProvider()
            XCTAssertEqual(try JSONDecoder().decode(ClipboardItem.self, from: JSONEncoder().encode(selected)).rtfData, bytes)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(store.dbURL.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA schema_version", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_wal_checkpoint_v2(db, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil), SQLITE_OK)
        let dragged: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: NSPasteboard.PasteboardType.rtf.rawValue) { data, _ in
                continuation.resume(returning: data)
            }
        }
        XCTAssertEqual(dragged, bytes)
        XCTAssertEqual(board.data(forType: .rtf), bytes)
    }

    func testPanelProjectionDoesNotChangeGeneralSearchOrHotPayloads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let hot = ClipboardItem(content: "title hot", rtfData: Data([42]), type: .richText)
        let rich = ClipboardItem(content: "title old", rtfData: Data([13]), type: .richText)
        let plain = ClipboardItem(content: "title plain")
        try store.saveItems([hot, rich, plain])
        let data = snapshot(items: [hot], store: store)
        let panel = ClipboardPanelSearch.computePage(snapshot: data, query: "title", filter: .text, visibleCount: 10)
        let full = ClipboardSearchService.search("title", snapshot: data)
        XCTAssertEqual(panel.items, full)
        XCTAssertEqual(panel.items.filter(\.hasDeferredRichText).map(\.id), [rich.id])
        XCTAssertFalse(full.contains(where: \.hasDeferredRichText))
        XCTAssertEqual(panel.items.first { $0.id == hot.id }?.rtfData, Data([42]))
    }

    @MainActor
    func testPanelStartsWithRecentPageAndExtendsItInOrder() {
        let rows = (0..<235).map { ClipboardItem(content: "recent \($0)") }
        let data = snapshot(items: rows, store: InMemoryClipboardHistoryStore())
        let search = ClipboardPanelSearch(initialItems: rows)
        XCTAssertEqual(search.page.items, Array(rows.prefix(ClipboardPanelSearch.renderPageSize)))
        XCTAssertEqual(search.page.totalCount, rows.count)
        XCTAssertTrue(search.page.hasMore)
        search.update(snapshot: data, text: "", filter: .all, loadMore: true) { page in
            XCTAssertFalse(page.hasMore)
            XCTAssertEqual(page.items, rows)
        }
        search.dismiss()
        XCTAssertTrue(search.page.items.isEmpty)
        XCTAssertFalse(search.isSearching)
        search.update(snapshot: data, text: "", filter: .all, reset: true) { page in
            XCTAssertTrue(page.hasMore)
            XCTAssertEqual(page.items.count, ClipboardPanelSearch.renderPageSize)
        }
    }

    @MainActor
    func testPanelDisposalDetachesTheViewAndDelegate() {
        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 480),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        let view = NSView()
        panel.contentView = view
        let target = MochiPressView()
        view.addSubview(target)
        target.update = { _, _ in }
        panel.registerForDraggedTypes([.fileURL])
        XCTAssertTrue(panel.pressTargets.contains(target))
        XCTAssertTrue(view.window === panel)
        panel.disposeClipboardPanel()
        XCTAssertNil(view.window)
        XCTAssertNil(panel.contentView)
        XCTAssertNil(panel.delegate)
        XCTAssertNil(target.update)
        XCTAssertNil(target.superview)
        XCTAssertTrue(panel.pressTargets.allObjects.isEmpty)
    }

    func testCompressedPreviewsPreserveGraphemesAcrossDecodeBoundaries() {
        let units = ["abc", "你", "a🌻", "cafe\u{301}", "👩🏾‍💻👨‍👨‍👧‍👦", "a" + String(repeating: "\u{301}", count: 200)]
        for unit in units {
            let original = String(repeating: unit, count: 12_000)
            let item = ClipboardItem(content: original, type: .richText)
            XCTAssertLessThan(item.text.storedByteCount, original.utf8.count)
            XCTAssertEqual(item.displayText, String(original.prefix(50)) + "...")
            XCTAssertEqual(item.content, original)
            XCTAssertEqual(item.text.textForDisplay(upTo: 2048).prefix(2049), original.prefix(2049))
        }
        let large = ClipboardItem(content: String(repeating: "很长的中文", count: 10_000))
        XCTAssertLessThan(large.text.textForDisplay(upTo: 50).utf8.count, 256)
        XCTAssertLessThan(large.text.textForDisplay(upTo: 2048).utf8.count, 8300)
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
