import Foundation
import SQLite3

extension SQLiteHistoryStore {
    private func openSearchDatabase() throws -> OpaquePointer {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = connection else {
            sqlite3_close(connection)
            throw StoreError.databaseNotOpen
        }
        sqlite3_busy_timeout(db, 1000)
        sqlite3_exec(db, "PRAGMA cache_size=-512", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA mmap_size=67108864", nil, nil, nil)
        return db
    }

    private func withSearchDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let db = try openSearchDatabase()
        defer { sqlite3_close(db) }
        sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        return try body(db)
    }

    final class PanelReader: @unchecked Sendable {
        private let db: OpaquePointer
        private let lock = NSLock()
        private let cache = NSCache<NSNumber, NSData>()

        init(store: SQLiteHistoryStore) throws {
            let connection = try store.openSearchDatabase()
            guard sqlite3_exec(connection, "BEGIN", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(connection)
                throw StoreError.databaseNotOpen
            }
            db = connection
            cache.countLimit = 10
            cache.totalCostLimit = 1024 * 1024
        }

        deinit { sqlite3_close(db) }

        func load(_ ids: [UUID], store: SQLiteHistoryStore) throws -> [UUID: ClipboardItem] {
            try lock.withLock {
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                let sql = """
                SELECT id, content, NULL, type, timestamp, is_pinned, use_count, image_hash, image_file_name,
                       ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc,
                       rtf_enc, is_enc, is_screenshot,
                       CASE WHEN is_enc = 0 AND rtf_data IS NOT NULL THEN rowid END
                FROM clipboard_items WHERE id IN (\(placeholders))
                """
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                    throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(statement) }
                for (i, id) in ids.enumerated() {
                    sqlite3_bind_text(statement, Int32(i + 1), id.uuidString, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                }
                var rows = [UUID: ClipboardItem](minimumCapacity: ids.count)
                while !Task.isCancelled {
                    let status = sqlite3_step(statement)
                    if status == SQLITE_DONE { break }
                    guard status == SQLITE_ROW else { throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db))) }
                    guard var item = store.readRow(statement) else { continue }
                    if sqlite3_column_type(statement, 18) != SQLITE_NULL {
                        item.deferRichText(to: self, row: sqlite3_column_int64(statement, 18))
                    }
                    rows[item.id] = item
                }
                return rows
            }
        }

        func richText(row: Int64, prefetch: Bool = false) -> Data? {
            let key = NSNumber(value: row)
            if let cached = cache.object(forKey: key) { return Data(referencing: cached) }
            return lock.withLock {
                if let cached = cache.object(forKey: key) { return Data(referencing: cached) }
                var statement: OpaquePointer?
                if prefetch && Task.isCancelled { return nil }
                let sql = """
                SELECT rtf_data FROM clipboard_items WHERE rowid = ? AND is_enc = 0
                \(prefetch ? "AND length(rtf_data) <= ?" : "")
                """
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_int64(statement, 1, row)
                if prefetch { sqlite3_bind_int64(statement, 2, Int64(cache.totalCostLimit / 2)) }
                guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_BLOB else { return nil }
                let count = Int(sqlite3_column_bytes(statement, 0))
                if count == 0 { return Data() }
                guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
                let data = Data(bytes: bytes, count: count)
                if count <= cache.totalCostLimit / 2 { cache.setObject(data as NSData, forKey: key, cost: count) }
                return data
            }
        }
    }

    func visitExportItems(includeRichText: Bool, _ visit: (ClipboardItem) throws -> Void) throws {
        try withSearchDatabase { db in
            let sql = """
            SELECT id, content, \(includeRichText ? "rtf_data" : "NULL"), type, timestamp, is_pinned,
                   use_count, image_hash, image_file_name, ocr_text, source_bundle_id, source_app_name,
                   is_sensitive, expires_at, NULL, NULL, is_enc, is_screenshot
            FROM clipboard_items
            WHERE is_sensitive = 0 AND is_enc = 0
            ORDER BY is_pinned DESC, timestamp DESC, rowid ASC
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
                throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { return }
                guard status == SQLITE_ROW else { throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db))) }
                try autoreleasepool {
                    guard let raw = columnText(stmt, 0), let id = UUID(uuidString: raw),
                          let item = readRow(stmt, knownID: id) else { throw DataPortError.invalidArchive }
                    try visit(item)
                }
            }
        }
    }

    func visitSearchCandidates(excluding ids: Set<UUID>, _ visit: (ClipboardItem) -> Bool) throws {
        try visitSearchCandidates(excluding: ids, rankingFor: nil, visit)
    }

    func visitSearchCandidates(
        excluding ids: Set<UUID>, hotOffsets: [UUID: Int] = [:], rankingFor query: FuzzySearch.ParsedQuery?,
        _ visit: (ClipboardItem) -> Bool
    ) throws {
        try withSearchDatabase { db in
            let type = query?.typeFilter
            let columns: String
            if let query {
                let source = query.appFilter == nil ? "NULL, NULL" : "source_bundle_id, source_app_name"
                columns = """
                id, content, NULL, type, NULL, NULL, NULL, NULL, NULL, ocr_text, \(source),
                NULL, expires_at, content_enc, NULL, is_enc, NULL
                """
            } else {
                columns = """
                id, content, NULL, type, timestamp, is_pinned, use_count, image_hash, image_file_name,
                ocr_text, source_bundle_id, source_app_name, is_sensitive, expires_at, content_enc,
                NULL, is_enc, is_screenshot
                """
            }
            let sql = """
            SELECT \(columns)
            FROM clipboard_items
            WHERE (expires_at IS NULL OR expires_at > ?) \(type == nil ? "" : "AND type = ?")
            ORDER BY is_pinned DESC, timestamp DESC, rowid ASC
            """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
                throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date.timeIntervalSinceReferenceDate)
            if let type { sqlite3_bind_text(stmt, 2, type.rawValue, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
            while !Task.isCancelled {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE || Task.isCancelled { break }
                guard status == SQLITE_ROW else {
                    throw StoreError.queryFailed(String(cString: sqlite3_errmsg(db)))
                }
                guard let raw = columnText(stmt, 0), let id = UUID(uuidString: raw),
                      hotOffsets[id] == nil, !ids.contains(id), let item = readRow(stmt, knownID: id) else { continue }
                if !visit(item) { break }
            }
        }
    }

    func searchFTS(_ query: String, limit: Int = 500) -> [UUID] {
        (try? withSearchDatabase { db in
            searchFTS(query, limit: limit, db: db)
        }) ?? []
    }

    private func searchFTS(_ query: String, limit: Int, db: OpaquePointer) -> [UUID] {
        let boundedLimit = max(0, min(limit, Int(Int32.max)))
        guard boundedLimit > 0 else { return [] }
        let rawTokens = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return [] }
        let sanitized = Self.sanitizeFTSQuery(query)
        guard !sanitized.isEmpty else {
            return searchLike(db: db, tokens: rawTokens, limit: boundedLimit)
        }

        let sql = """
        SELECT ci.id
        FROM clipboard_fts
        JOIN clipboard_items ci ON ci.rowid = clipboard_fts.rowid
        WHERE clipboard_fts MATCH ?
        ORDER BY ci.is_pinned DESC, bm25(clipboard_fts) ASC, ci.timestamp DESC, ci.rowid ASC
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            return searchLike(db: db, tokens: rawTokens, limit: boundedLimit)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sanitized, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_int(stmt, 2, Int32(boundedLimit))

        var uuids: [UUID] = []
        while !Task.isCancelled, sqlite3_step(stmt) == SQLITE_ROW {
            if let idStr = columnText(stmt, 0), let uuid = UUID(uuidString: idStr) {
                uuids.append(uuid)
            }
        }
        if Task.isCancelled || !uuids.isEmpty { return uuids }
        return searchLike(db: db, tokens: rawTokens, limit: boundedLimit)
    }

    private func searchLike(db: OpaquePointer, tokens: [String], limit: Int) -> [UUID] {
        let terms = tokens.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        let boundedLimit = max(0, min(limit, Int(Int32.max)))
        guard boundedLimit > 0 else { return [] }

        let whereClause = terms.map { _ in "(content LIKE ? ESCAPE '\\' OR ocr_text LIKE ? ESCAPE '\\' OR source_app_name LIKE ? ESCAPE '\\')" }.joined(separator: " AND ")
        let sql = """
        SELECT id
        FROM clipboard_items
        WHERE \(whereClause)
        ORDER BY is_pinned DESC, timestamp DESC, rowid ASC
        LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var bindIndex: Int32 = 1
        for term in terms {
            let pattern = "%\(Self.escapeLikePattern(term))%"
            sqlite3_bind_text(stmt, bindIndex, pattern, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(stmt, bindIndex + 1, pattern, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(stmt, bindIndex + 2, pattern, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            bindIndex += 3
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(boundedLimit))

        var uuids: [UUID] = []
        while !Task.isCancelled, sqlite3_step(stmt) == SQLITE_ROW {
            if let idStr = columnText(stmt!, 0), let uuid = UUID(uuidString: idStr) {
                uuids.append(uuid)
            }
        }
        return uuids
    }

    static func escapeLikePattern(_ term: String) -> String {
        term.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func sanitizeFTSQuery(_ raw: String) -> String {
        var cleaned = raw
        for ch: Character in "\"*()^:-+{}~," {
            cleaned = cleaned.replacingOccurrences(of: String(ch), with: " ")
        }
        let reserved: Set<String> = ["AND", "OR", "NOT", "NEAR"]
        let tokens = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .compactMap { token -> String? in
                guard !token.isEmpty, !reserved.contains(token.uppercased()) else { return nil }
                if token.count >= 3 { return token }
                if token.count == 2, token.unicodeScalars.allSatisfy({ $0.value > 0x2E7F }) {
                    return "\"\(token)\""
                }
                return nil
            }
        guard !tokens.isEmpty else { return "" }
        return tokens.joined(separator: " ")
    }
}
