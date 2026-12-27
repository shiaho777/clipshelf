import Foundation
import os

#if canImport(SQLite3)
import SQLite3
#endif

let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class SQLiteHistoryStore: ClipboardHistoryStore, @unchecked Sendable {
    private var db: OpaquePointer?
    private let itemsLock = NSLock()
    private let dbLock = NSRecursiveLock()
    private var lastKnownItems: [UUID: ClipboardItem] = [:]
    private var lastKnownOrder: [UUID] = []
    private var deletedIDs: Set<UUID> = []
    private var fingerprints: [UUID: Int] = [:]
    let dbURL: URL
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "SQLiteStore")

    init(storageDirectory: URL) {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        self.dbURL = storageDirectory.appendingPathComponent("history.db")
        openDatabase()
        runMigrations()
        withDatabaseLock {
            encryptLegacySensitiveRowsLocked()
        }
    }

    func optimizeForClose() {
        withDatabaseLock {
            exec("PRAGMA optimize")
        }
    }

    deinit {
        dbLock.lock()
        defer { dbLock.unlock() }
        for stmt in cachedStatements.values {
            sqlite3_finalize(stmt)
        }
        cachedStatements.removeAll()
        if let db { sqlite3_close(db) }
    }

    func loadItems() throws -> [ClipboardItem] {
        try loadItems(limit: nil)
    }

    func loadItems(limit: Int?) throws -> [ClipboardItem] {
        try withDatabaseLock {
            try loadItemsLocked(limit: limit)
        }
    }

    func itemCount() throws -> Int {
        try withDatabaseLock {
            itemCountLocked()
        }
    }

    func allImageFileNames(excludingIDs: Set<UUID>) throws -> Set<String> {
        try withDatabaseLock {
            try allImageFileNamesLocked(excludingIDs: excludingIDs)
        }
    }

    private func allImageFileNamesLocked(excludingIDs: Set<UUID>) throws -> Set<String> {
        guard let db else { throw StoreError.databaseNotOpen }
        var names = Set<String>()

        func collect(from sql: String, bind: ((OpaquePointer) -> Void)? = nil) throws {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if let bind, let stmt { bind(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    names.insert(String(cString: c))
                }
            }
        }

        if excludingIDs.isEmpty {
            try collect(from: "SELECT DISTINCT image_file_name FROM clipboard_items WHERE image_file_name IS NOT NULL")
        } else {
            let ids = Array(excludingIDs)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = ids[start..<min(start + 500, ids.count)]
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                try collect(from: "SELECT DISTINCT image_file_name FROM clipboard_items WHERE image_file_name IS NOT NULL AND id NOT IN (\(placeholders))") { stmt in
                    for (index, id) in chunk.enumerated() {
                        sqlite3_bind_text(stmt, Int32(index + 1), id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    }
                }
            }
        }
        return names
    }

    func loadItem(id: UUID) throws -> ClipboardItem? {
        try withDatabaseLock {
            try loadItemLocked(id: id)
        }
    }

    func loadItems(ids: [UUID]) throws -> [UUID: ClipboardItem] {
        guard !ids.isEmpty else { return [:] }
        return try withDatabaseLock {
            try loadItemsByIdsLocked(ids)
        }
    }

    private func loadItemsByIdsLocked(_ ids: [UUID]) throws -> [UUID: ClipboardItem] {
        guard let db else { throw StoreError.databaseNotOpen }
        var result: [UUID: ClipboardItem] = [:]
        var missing: [UUID] = []
        for id in ids {
            if let cached = itemsLock.withLock({ lastKnownItems[id] }) {
                result[id] = cached
            } else {
                missing.append(id)
            }
        }
        guard !missing.isEmpty else { return result }
        let placeholders = missing.map { _ in "?" }.joined(separator: ",")
        let sql = "SELECT id, content, rtf_data, type, timestamp, is_pinned, use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc, rtf_enc, is_enc, is_screenshot FROM clipboard_items WHERE id IN (\(placeholders))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (offset, id) in missing.enumerated() {
            sqlite3_bind_text(stmt, Int32(offset + 1), id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = readRow(stmt) {
                result[item.id] = item
            }
        }
        return result
    }

    private func loadItemsLocked(limit: Int?) throws -> [ClipboardItem] {
        guard let db else { throw StoreError.databaseNotOpen }

        let selectCols = "id, content, rtf_data, type, timestamp, is_pinned, use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc, rtf_enc, is_enc, is_screenshot"

        func fetch(_ sql: String) throws -> [ClipboardItem] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            var rows: [ClipboardItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let item = readRow(stmt!) {
                    rows.append(item)
                }
            }
            return rows
        }

        let items: [ClipboardItem]
        if let limit, limit >= 0 {
            let pinned = try fetch("SELECT \(selectCols) FROM clipboard_items WHERE is_pinned = 1 ORDER BY timestamp DESC")
            let remaining = max(0, limit - pinned.count)
            let unpinned: [ClipboardItem]
            if remaining > 0 {
                unpinned = try fetch("SELECT \(selectCols) FROM clipboard_items WHERE is_pinned = 0 ORDER BY timestamp DESC LIMIT \(remaining)")
            } else {
                unpinned = []
            }
            items = pinned + unpinned
        } else {
            items = try fetch("SELECT \(selectCols) FROM clipboard_items ORDER BY is_pinned DESC, timestamp DESC")
        }

        itemsLock.withLock {
            for item in items {
                lastKnownItems[item.id] = item
                fingerprints[item.id] = Self.persistenceFingerprint(of: item)
            }
            if limit == nil {
                lastKnownOrder = items.map(\.id)
            } else {
                let loadedIDs = Set(items.map(\.id))
                var merged = items.map(\.id)
                for id in lastKnownOrder where !loadedIDs.contains(id) {
                    merged.append(id)
                }
                lastKnownOrder = merged
            }
        }
        return items
    }


    private func loadItemLocked(id: UUID) throws -> ClipboardItem? {
        guard let db else { throw StoreError.databaseNotOpen }
        if let cached = itemsLock.withLock({ lastKnownItems[id] }) {
            return cached
        }
        let sql = "SELECT id, content, rtf_data, type, timestamp, is_pinned, use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc, rtf_enc, is_enc, is_screenshot FROM clipboard_items WHERE id = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let idString = id.uuidString
        sqlite3_bind_text(stmt, 1, idString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let item = readRow(stmt!) else { return nil }
        itemsLock.withLock {
            lastKnownItems[item.id] = item
            fingerprints[item.id] = Self.persistenceFingerprint(of: item)
        }
        return item
    }

    @discardableResult
    func saveItems(_ items: [ClipboardItem]) throws -> Bool {
        try withDatabaseLock {
            try saveItemsLocked(items)
        }
    }

    private func saveItemsLocked(_ items: [ClipboardItem]) throws -> Bool {
        guard let db else { throw StoreError.databaseNotOpen }

        var newMap = [UUID: ClipboardItem](minimumCapacity: items.count)
        var incomingFP = [UUID: Int](minimumCapacity: items.count)
        for item in items where newMap[item.id] == nil {
            newMap[item.id] = item
            incomingFP[item.id] = Self.persistenceFingerprint(of: item)
        }
        let newIDs = Set(newMap.keys)

        let known = itemsLock.withLock { (lastKnownItems, fingerprints) }
        let toInsert = newIDs.subtracting(known.0.keys).subtracting(deletedIDs)
        let toUpdate: [ClipboardItem] = newIDs.intersection(known.0.keys).compactMap { id in
            guard let incoming = newMap[id], let fp = incomingFP[id] else { return nil }
            if let knownFP = known.1[id], knownFP == fp { return nil }
            guard let current = known.0[id] else { return nil }
            if incoming == current { return nil }
            var merged = incoming
            if current.useCount > merged.useCount { merged.useCount = current.useCount }
            if current.timestamp > merged.timestamp { merged.timestamp = current.timestamp }
            return merged
        }

        guard !toInsert.isEmpty || !toUpdate.isEmpty else { return false }

        exec("BEGIN")
        let insertItems = toInsert.compactMap { newMap[$0] }
        let result = insertItemsPrepared(insertItems + toUpdate)

        guard result.allStepsOK else {
            exec("ROLLBACK")
            logger.error("saveItems: one or more writes failed — transaction rolled back; will retry on next save")
            return false
        }

        exec("COMMIT")
        itemsLock.withLock {
            for id in result.writtenIDs {
                if let item = newMap[id] {
                    lastKnownItems[id] = item
                    fingerprints[id] = Self.persistenceFingerprint(of: item)
                }
            }
            var order = items.map(\.id)
            for id in lastKnownOrder where !newIDs.contains(id) {
                order.append(id)
            }
            lastKnownOrder = order
        }
        return true
    }

    @discardableResult
    func trimUnpinned(to maxUnpinned: Int) throws -> Set<UUID> {
        try withDatabaseLock {
            try trimUnpinnedLocked(to: maxUnpinned)
        }
    }

    private func trimUnpinnedLocked(to maxUnpinned: Int) throws -> Set<UUID> {
        guard let db else { throw StoreError.databaseNotOpen }
        let bounded = max(0, maxUnpinned)
        var countStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM clipboard_items WHERE is_pinned = 0", -1, &countStmt, nil) == SQLITE_OK, let countStmt else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(countStmt) }
        guard sqlite3_step(countStmt) == SQLITE_ROW else { return [] }
        let unpinnedCount = Int(sqlite3_column_int64(countStmt, 0))
        guard unpinnedCount > bounded else { return [] }
        let sql = """
        SELECT id FROM clipboard_items
        WHERE is_pinned = 0
        ORDER BY timestamp DESC
        LIMIT -1 OFFSET \(bounded)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var ids = Set<UUID>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                let idString = String(cString: cString)
                if let id = UUID(uuidString: idString) {
                    ids.insert(id)
                }
            }
        }
        guard !ids.isEmpty else { return [] }
        _ = try deleteItemsLocked(ids: ids)
        return ids
    }

    @discardableResult
    func deleteUnpinned() throws -> Set<UUID> {
        try withDatabaseLock {
            try deleteUnpinnedLocked()
        }
    }

    private func deleteUnpinnedLocked() throws -> Set<UUID> {
        guard db != nil else { throw StoreError.databaseNotOpen }
        let sql = "SELECT id FROM clipboard_items WHERE is_pinned = 0"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var ids = Set<UUID>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                let idString = String(cString: cString)
                if let id = UUID(uuidString: idString) {
                    ids.insert(id)
                }
            }
        }
        guard !ids.isEmpty else { return [] }
        _ = try deleteItemsLocked(ids: ids)
        return ids
    }

    @discardableResult
    func deleteExpired(before date: Date) throws -> Set<UUID> {
        try withDatabaseLock {
            try deleteExpiredLocked(before: date)
        }
    }

    private func deleteExpiredLocked(before date: Date) throws -> Set<UUID> {
        guard db != nil else { throw StoreError.databaseNotOpen }
        let sql = "SELECT id FROM clipboard_items WHERE expires_at IS NOT NULL AND expires_at <= ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, date.timeIntervalSinceReferenceDate)
        var ids = Set<UUID>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                let idString = String(cString: cString)
                if let id = UUID(uuidString: idString) {
                    ids.insert(id)
                }
            }
        }
        guard !ids.isEmpty else { return [] }
        _ = try deleteItemsLocked(ids: ids)
        return ids
    }

    @discardableResult
    func deleteUnpinnedOlderThan(_ date: Date) throws -> Set<UUID> {
        try withDatabaseLock {
            try deleteUnpinnedOlderThanLocked(date)
        }
    }

    private func deleteUnpinnedOlderThanLocked(_ date: Date) throws -> Set<UUID> {
        guard db != nil else { throw StoreError.databaseNotOpen }
        let sql = "SELECT id FROM clipboard_items WHERE is_pinned = 0 AND timestamp < ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, date.timeIntervalSinceReferenceDate)
        var ids = Set<UUID>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                let idString = String(cString: cString)
                if let id = UUID(uuidString: idString) {
                    ids.insert(id)
                }
            }
        }
        guard !ids.isEmpty else { return [] }
        _ = try deleteItemsLocked(ids: ids)
        return ids
    }

    @discardableResult
    func upsertItem(_ item: ClipboardItem) throws -> Bool {
        try withDatabaseLock {
            try upsertItemLocked(item)
        }
    }

    private func upsertItemLocked(_ item: ClipboardItem) throws -> Bool {
        guard db != nil else { throw StoreError.databaseNotOpen }

        let fp = Self.persistenceFingerprint(of: item)
        let known = itemsLock.withLock { (lastKnownItems[item.id], fingerprints[item.id]) }
        if let knownFP = known.1, knownFP == fp { return false }
        if let current = known.0, current == item { return false }
        if known.0 == nil && deletedIDs.contains(item.id) { return false }

        exec("BEGIN")
        let result = insertItemsPrepared([item])

        if result.allStepsOK {
            exec("COMMIT")
            if result.writtenIDs.contains(item.id) {
                itemsLock.withLock {
                    lastKnownItems[item.id] = item
                    fingerprints[item.id] = fp
                    if known.0 == nil {
                        lastKnownOrder.insert(item.id, at: 0)
                    }
                }
            }
            return result.writtenIDs.contains(item.id)
        }

        exec("ROLLBACK")
        logger.error("upsertItem failed; transaction rolled back")
        return false
    }

    @discardableResult
    func deleteItems(ids: Set<UUID>) throws -> Bool {
        try withDatabaseLock {
            try deleteItemsLocked(ids: ids)
        }
    }

    private func deleteItemsLocked(ids: Set<UUID>) throws -> Bool {
        guard db != nil else { throw StoreError.databaseNotOpen }
        guard !ids.isEmpty else { return false }

        exec("BEGIN")
        let anyFailed = !deleteItemsPrepared(ids)

        if anyFailed {
            exec("ROLLBACK")
            logger.error("deleteItems failed; transaction rolled back")
            return false
        }

        exec("COMMIT")
        deletedIDs.formUnion(ids)
        itemsLock.withLock {
            for id in ids {
                lastKnownItems.removeValue(forKey: id)
                fingerprints.removeValue(forKey: id)
            }
            lastKnownOrder.removeAll { ids.contains($0) }
        }
        return true
    }

    @discardableResult
    func updateUseCount(id: UUID, useCount: Int) throws -> Bool {
        try withDatabaseLock {
            try updateUseCountLocked(id: id, useCount: useCount)
        }
    }

    @discardableResult
    func updateUseCounts(_ useCountsByID: [UUID: Int]) throws -> Bool {
        try withDatabaseLock {
            try updateUseCountsLocked(useCountsByID)
        }
    }

    private func updateUseCountsLocked(_ useCountsByID: [UUID: Int]) throws -> Bool {
        guard db != nil else { throw StoreError.databaseNotOpen }
        guard !useCountsByID.isEmpty else { return false }

        let changes = useCountsByID.compactMap { id, useCount -> (UUID, Int, ClipboardItem)? in
            guard var item = itemsLock.withLock({ lastKnownItems[id] }), item.useCount != useCount else { return nil }
            item.useCount = useCount
            return (id, useCount, item)
        }
        guard !changes.isEmpty else { return false }

        exec("BEGIN")
        var anyFailed = false
        if let stmt = cachedStatement("UPDATE clipboard_items SET use_count = ? WHERE id = ?") {
            for (id, useCount, _) in changes {
                sqlite3_bind_int(stmt, 1, Int32(useCount))
                sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    anyFailed = true
                    break
                }
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        } else {
            anyFailed = true
        }
        if anyFailed {
            exec("ROLLBACK")
            logger.error("updateUseCounts failed")
            return false
        }
        exec("COMMIT")

        itemsLock.withLock {
            for (id, _, item) in changes {
                lastKnownItems[id] = item
                fingerprints[id] = Self.persistenceFingerprint(of: item)
            }
        }
        return true
    }

    private func updateUseCountLocked(id: UUID, useCount: Int) throws -> Bool {
        guard db != nil else { throw StoreError.databaseNotOpen }

        let current = itemsLock.withLock { lastKnownItems[id] }
        guard var item = current, item.useCount != useCount else { return false }

        let ok = execBind("UPDATE clipboard_items SET use_count = ? WHERE id = ?", bind: { stmt in
            sqlite3_bind_int(stmt, 1, Int32(useCount))
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        })
        guard ok else {
            logger.error("updateUseCount failed")
            return false
        }

        item.useCount = useCount
        itemsLock.withLock {
            lastKnownItems[id] = item
            fingerprints[id] = Self.persistenceFingerprint(of: item)
        }
        return true
    }

    @discardableResult
    func migrateFromJSON(storageDirectory: URL) -> Bool {
        withDatabaseLock {
            migrateFromJSONLocked(storageDirectory: storageDirectory)
        }
    }

    private func migrateFromJSONLocked(storageDirectory: URL) -> Bool {
        let jsonURL = storageDirectory.appendingPathComponent("history.json")
        let fm = FileManager.default
        guard fm.fileExists(atPath: jsonURL.path) else { return false }

        do {
            let data = try Data(contentsOf: jsonURL)
            let items = try JSONDecoder().decode([ClipboardItem].self, from: data)
            guard !items.isEmpty else {
                try fm.moveItem(at: jsonURL, to: jsonURL.appendingPathExtension("migrated"))
                return true
            }

            exec("BEGIN TRANSACTION")
            guard insertItemsPrepared(items).allStepsOK else {
                exec("ROLLBACK")
                return false
            }
            exec("COMMIT")

            var knownItems = [UUID: ClipboardItem](minimumCapacity: items.count)
            var knownFingerprints = [UUID: Int](minimumCapacity: items.count)
            for item in items where knownItems[item.id] == nil {
                knownItems[item.id] = item
                knownFingerprints[item.id] = Self.persistenceFingerprint(of: item)
            }
            lastKnownItems = knownItems
            fingerprints = knownFingerprints
            lastKnownOrder = items.map(\.id)

            let migratedURL = jsonURL.appendingPathExtension("migrated")
            try? fm.removeItem(at: migratedURL)
            try fm.moveItem(at: jsonURL, to: migratedURL)
            logger.info("Migrated \(items.count) items from JSON to SQLite")
            return true
        } catch {
            logger.error("JSON migration failed: \(error.localizedDescription)")
            return false
        }
    }

    private func openDatabase() {
        let status = sqlite3_open(dbURL.path, &db)
        if status != SQLITE_OK {
            logger.error("Failed to open SQLite database: \(status)")
            db = nil
        } else {
            exec("PRAGMA journal_mode=WAL")
            exec("PRAGMA synchronous=NORMAL")
            exec("PRAGMA busy_timeout=5000")
        }
    }

    private func getUserVersion() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private func setUserVersion(_ version: Int) {
        exec("PRAGMA user_version = \(version)")
    }

    private func runMigrations() {
        guard db != nil else { return }
        let currentVersion = getUserVersion()
        let pendingMigrations = Self.migrations.filter { $0.version > currentVersion }
        guard !pendingMigrations.isEmpty else { return }

        for migration in pendingMigrations {
            logger.info("Running schema migration to version \(migration.version)")
            exec("BEGIN")
            if exec(migration.sql) {
                if migration.version == 7 { backfillFingerprintsLocked() }
                setUserVersion(migration.version)
                exec("COMMIT")
                logger.info("Migration v\(migration.version) committed")
            } else {
                exec("ROLLBACK")
                logger.error("Migration v\(migration.version) failed — rolled back; stopping further migrations")
                break
            }
        }
        logger.info("Database at schema version \(self.getUserVersion())")
    }

    static func persistenceFingerprint(of item: ClipboardItem) -> Int {
        var hasher = Hasher()
        hasher.combine(item.id)
        hasher.combine(item.content)
        hasher.combine(item.type)
        hasher.combine(item.timestamp)
        hasher.combine(item.isPinned)
        hasher.combine(item.useCount)
        hasher.combine(item.imageHash)
        hasher.combine(item.imageFileName)
        hasher.combine(item.ocrText)
        hasher.combine(item.sourceBundleID)
        hasher.combine(item.sourceAppName)
        hasher.combine(item.isSensitive)
        hasher.combine(item.expiresAt)
        hasher.combine(item.isScreenshot)
        hasher.combine(item.imageData?.count ?? -1)
        hasher.combine(item.rtfData?.count ?? -1)
        if let data = item.imageData { hasher.combine(data.prefix(64)) }
        if let data = item.rtfData { hasher.combine(data.prefix(64)) }
        return hasher.finalize()
    }

    private func backfillFingerprintsLocked() {
        guard let db else { return }
        let selectCols = "id, content, rtf_data, type, timestamp, is_pinned, use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc, rtf_enc, is_enc, is_screenshot"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(selectCols) FROM clipboard_items", -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        var updates: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let item = readRow(stmt) else { continue }
            updates.append((item.id.uuidString, Self.persistenceFingerprint(of: item)))
        }
        sqlite3_finalize(stmt)
        guard !updates.isEmpty else { return }
        guard let updateStmt = cachedStatement("UPDATE clipboard_items SET fp = ? WHERE id = ?") else { return }
        for (id, fingerprint) in updates {
            sqlite3_bind_int64(updateStmt, 1, sqlite3_int64(fingerprint))
            sqlite3_bind_text(updateStmt, 2, id, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            _ = sqlite3_step(updateStmt)
            sqlite3_reset(updateStmt)
            sqlite3_clear_bindings(updateStmt)
        }
        sqlite3_reset(updateStmt)
        sqlite3_clear_bindings(updateStmt)
        itemsLock.withLock {
            for (id, fingerprint) in updates {
                if let uuid = UUID(uuidString: id) { fingerprints[uuid] = fingerprint }
            }
        }
    }

    private func encryptLegacySensitiveRowsLocked() {
        guard let db else { return }
        var stmt: OpaquePointer?
        struct LegacyRow {
            let id: String
            let content: String
            let rtf: Data?
        }
        var rows: [LegacyRow] = []
        if sqlite3_prepare_v2(db, "SELECT id, content, rtf_data FROM clipboard_items WHERE is_sensitive = 1 AND is_enc = 0", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(stmt, 0) else { continue }
                let content = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                var rtf: Data?
                if sqlite3_column_type(stmt, 2) != SQLITE_NULL,
                   let blob = sqlite3_column_blob(stmt, 2) {
                    rtf = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 2)))
                }
                rows.append(LegacyRow(id: String(cString: idC), content: content, rtf: rtf))
            }
            sqlite3_finalize(stmt)
        }
        guard !rows.isEmpty else { return }

        exec("BEGIN")
        var migratedCount = 0
        for row in rows {
            guard let contentData = row.content.data(using: .utf8),
                  let encContent = try? EncryptionService.shared.encrypt(contentData) else {
                logger.error("Could not encrypt legacy sensitive item \(row.id); leaving row unchanged for retry")
                continue
            }
            let encRtf = row.rtf.flatMap { try? EncryptionService.shared.encrypt($0) }
            let ok = execBind("UPDATE clipboard_items SET content = ?, rtf_data = NULL, content_enc = ?, rtf_enc = ?, is_enc = 1, ocr_text = NULL WHERE id = ?") { s in
                sqlite3_bind_text(s, 1, "[\u{1F512} Sensitive]", -1, SQLITE_TRANSIENT_DESTRUCTOR)
                encContent.withUnsafeBytes { sqlite3_bind_blob(s, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
                if let encRtf {
                    encRtf.withUnsafeBytes { sqlite3_bind_blob(s, 3, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
                } else {
                    sqlite3_bind_null(s, 3)
                }
                sqlite3_bind_text(s, 4, row.id, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            }
            if ok { migratedCount += 1 }
        }
        exec("COMMIT")
        if migratedCount > 0 {
            logger.info("Encrypted \(migratedCount) legacy sensitive item(s)")
        }
    }

    private func insertItemsPrepared(_ items: [ClipboardItem]) -> (allStepsOK: Bool, writtenIDs: Set<UUID>) {
        guard let db else { return (false, []) }
        let sql = """
        INSERT INTO clipboard_items
        (id, content, rtf_data, type, timestamp, is_pinned, use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc, rtf_enc, is_enc, is_screenshot)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
        content = excluded.content,
        rtf_data = excluded.rtf_data,
        type = excluded.type,
        timestamp = excluded.timestamp,
        is_pinned = excluded.is_pinned,
        use_count = excluded.use_count,
        image_hash = excluded.image_hash,
        image_file_name = excluded.image_file_name,
        ocr_text = excluded.ocr_text,
        source_bundle_id = excluded.source_bundle_id,
        source_app_name = excluded.source_app_name,
        is_sensitive = excluded.is_sensitive,
        expires_at = excluded.expires_at,
        content_enc = excluded.content_enc,
        rtf_enc = excluded.rtf_enc,
        is_enc = excluded.is_enc,
        is_screenshot = excluded.is_screenshot
        """
        guard let stmt = cachedStatement(sql) else { return (false, []) }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        var written: Set<UUID> = []
        for item in items {
            guard bindItem(item, to: stmt) else {
                logger.error("Refusing to persist sensitive item \(item.id.uuidString) without encryption — skipped")
                continue
            }
            if sqlite3_step(stmt) != SQLITE_DONE {
                logger.error("SQL step failed: \(String(cString: sqlite3_errmsg(db)))")
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                return (false, written)
            }
            written.insert(item.id)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return (true, written)
    }

    private func deleteItemsPrepared(_ ids: Set<UUID>) -> Bool {
        guard db != nil else { return false }
        guard !ids.isEmpty else { return true }
        guard let stmt = cachedStatement("DELETE FROM clipboard_items WHERE id = ?") else { return false }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        for id in ids {
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if sqlite3_step(stmt) != SQLITE_DONE {
                logger.error("SQL step failed: \(String(cString: sqlite3_errmsg(self.db!)))")
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                return false
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return true
    }

    private func bindItem(_ item: ClipboardItem, to stmt: OpaquePointer) -> Bool {
        var storedContent = item.content
        var contentEncData: Data?
        var rtfEncData: Data?
        let isEnc: Bool
        if item.isSensitive {
            guard let contentData = item.content.data(using: .utf8),
                  let encrypted = try? EncryptionService.shared.encrypt(contentData) else {
                return false
            }
            storedContent = "[\u{1F512} Sensitive]"
            contentEncData = encrypted
            if let rtf = item.rtfData { rtfEncData = try? EncryptionService.shared.encrypt(rtf) }
            isEnc = true
        } else {
            isEnc = false
        }

        sqlite3_bind_text(stmt, 1, item.id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(stmt, 2, storedContent, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        let rtfForColumn = isEnc ? nil : item.rtfData
        if let rtf = rtfForColumn {
            rtf.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_text(stmt, 4, item.type.rawValue, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_double(stmt, 5, item.timestamp.timeIntervalSinceReferenceDate)
        sqlite3_bind_int(stmt, 6, item.isPinned ? 1 : 0)
        sqlite3_bind_int(stmt, 7, Int32(item.useCount))
        bindOptionalText(stmt, 8, item.imageHash)
        bindOptionalText(stmt, 9, item.imageFileName)
        bindOptionalText(stmt, 10, isEnc ? nil : item.ocrText)
        bindOptionalText(stmt, 11, item.sourceBundleID)
        bindOptionalText(stmt, 12, item.sourceAppName)
        sqlite3_bind_int(stmt, 13, item.isSensitive ? 1 : 0)
        if let expires = item.expiresAt {
            sqlite3_bind_double(stmt, 14, expires.timeIntervalSinceReferenceDate)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        if let enc = contentEncData {
            enc.withUnsafeBytes { sqlite3_bind_blob(stmt, 15, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
        } else {
            sqlite3_bind_null(stmt, 15)
        }
        if let enc = rtfEncData {
            enc.withUnsafeBytes { sqlite3_bind_blob(stmt, 16, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
        } else {
            sqlite3_bind_null(stmt, 16)
        }
        sqlite3_bind_int(stmt, 17, isEnc ? 1 : 0)
        sqlite3_bind_int(stmt, 18, item.isScreenshot ? 1 : 0)
        return true
    }

    private func itemCountLocked() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM clipboard_items", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func saveEmbedding(_ vector: [Float32], for id: UUID) {
        withDatabaseLock {
            let data = SemanticSearchService.shared.float32ArrayToData(vector)
            let sql = "UPDATE clipboard_items SET embedding = ? WHERE id = ?"
            execBind(sql) { stmt in
                data.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
                sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            }
        }
    }

    func loadEmbeddings(limit: Int? = nil) -> [UUID: [Float32]] {
        withDatabaseLock {
            loadEmbeddingsLocked(limit: limit)
        }
    }

    private func loadEmbeddingsLocked(limit: Int?) -> [UUID: [Float32]] {
        guard let db else { return [:] }
        let sql: String
        if let limit {
            sql = "SELECT id, embedding FROM clipboard_items WHERE embedding IS NOT NULL ORDER BY is_pinned DESC, timestamp DESC LIMIT \(max(0, limit))"
        } else {
            sql = "SELECT id, embedding FROM clipboard_items WHERE embedding IS NOT NULL"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var result: [UUID: [Float32]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt!, 0),
                  let uuid = UUID(uuidString: idStr),
                  let blob = sqlite3_column_blob(stmt!, 1) else { continue }
            let len = sqlite3_column_bytes(stmt!, 1)
            let data = Data(bytes: blob, count: Int(len))
            result[uuid] = SemanticSearchService.shared.dataToFloat32Array(data)
        }
        return result
    }

    private var cachedStatements: [String: OpaquePointer] = [:]

    private func cachedStatement(_ sql: String) -> OpaquePointer? {
        if let stmt = cachedStatements[sql] {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            return stmt
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            logger.error("SQL prepare failed: \(String(cString: sqlite3_errmsg(self.db!)))")
            return nil
        }
        cachedStatements[sql] = stmt
        return stmt
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        if status != SQLITE_OK {
            logger.error("SQL exec failed (\(status)): \(String(cString: sqlite3_errmsg(self.db!)))")
            return false
        }
        return true
    }

    @discardableResult
    private func execBind(_ sql: String, bind: (OpaquePointer) -> Void) -> Bool {
        guard let stmt = cachedStatement(sql) else { return false }
        bind(stmt)
        let success = sqlite3_step(stmt) == SQLITE_DONE
        if !success {
            logger.error("SQL step failed: \(String(cString: sqlite3_errmsg(self.db!)))")
        }
        return success
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func withDatabaseLock<T>(_ work: () throws -> T) rethrows -> T {
        dbLock.lock()
        defer { dbLock.unlock() }
        return try work()
    }

    enum StoreError: Error {
        case databaseNotOpen
        case queryFailed(String)
    }
}
