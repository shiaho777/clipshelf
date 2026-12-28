import Foundation
import os

enum ClipboardSearchService {
    private static let logger = Logger(subsystem: "ClipShelf", category: "Search")

    struct Snapshot: Sendable {
        var items: [ClipboardItem] { itemByID.items }
        let itemByID: ClipboardItemLookup
        let embeddingCache: [UUID: ClipboardVector]
        let deletedIDs: Set<UUID>
        let store: ClipboardHistoryStore
        var pendingUseCounts: [UUID: Int] = [:]
        private(set) var deferRichText = false

        func forPanel() -> Snapshot {
            var snapshot = self
            snapshot.deferRichText = true
            return snapshot
        }

        func applyingPendingCount(to item: ClipboardItem) -> ClipboardItem {
            guard let count = pendingUseCounts[item.id], count > item.useCount else { return item }
            var updated = item
            updated.useCount = count
            return updated
        }

        func resolve(_ ids: [UUID], limit: Int?, matching predicate: (ClipboardItem) -> Bool) -> [ClipboardItem] {
            var results: [ClipboardItem] = []
            var reader: SQLiteHistoryStore.PanelReader?
            let batchSize = 256
            for offset in stride(from: 0, to: ids.count, by: batchSize) {
                if Task.isCancelled { break }
                let batch = ids[offset..<min(offset + batchSize, ids.count)]
                let missing = batch.filter {
                    itemByID.offsets[$0] == nil && itemByID.additional[$0] == nil && !deletedIDs.contains($0)
                }
                let loaded: [UUID: ClipboardItem]
                if missing.isEmpty {
                    loaded = [:]
                } else if deferRichText, let sqlite = store as? SQLiteHistoryStore {
                    do {
                        if reader == nil { reader = try SQLiteHistoryStore.PanelReader(store: sqlite) }
                        loaded = try reader?.load(missing, store: sqlite) ?? [:]
                    } catch {
                        loaded = (try? store.loadItems(ids: missing)) ?? [:]
                    }
                } else {
                    loaded = (try? store.loadItems(ids: missing)) ?? [:]
                }
                for id in batch {
                    guard let candidate = itemByID[id] ?? loaded[id] else { continue }
                    let item = applyingPendingCount(to: candidate)
                    guard predicate(item) else { continue }
                    results.append(item)
                    if results.count == limit { return results }
                }
            }
            return results
        }
    }

    static func inBackground<T: Sendable>(
        priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () -> T
    ) async -> T {
        let task = Task.detached(priority: priority, operation: work)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func search(
        _ query: String,
        limit: Int? = nil,
        where predicate: ((ClipboardItem) -> Bool)? = nil,
        snapshot: Snapshot
    ) -> [ClipboardItem] {
        guard !Task.isCancelled, limit.map({ $0 > 0 }) ?? true else { return [] }
        let now = Date()
        func eligible(_ item: ClipboardItem) -> Bool {
            !snapshot.deletedIDs.contains(item.id)
                && (item.expiresAt.map { $0 > now } ?? true)
                && predicate?(item) != false
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && predicate == nil {
            return Array(snapshot.items.lazy.filter(eligible).prefix(limit ?? Int.max))
        }
        let parsed = FuzzySearch.parseQuery(trimmed)
        func currentFullTextHit(_ id: UUID) -> Bool {
            guard let item = snapshot.itemByID[id] else { return true }
            let content = item.content.lowercased()
            return parsed.textTokens.allSatisfy { token in
                content.contains(token) || item.ocrText?.lowercased().contains(token) == true
                    || item.sourceAppName?.lowercased().contains(token) == true
            }
        }
        var fullTextIDs: [UUID] = []
        if !trimmed.isEmpty && !parsed.hasMetadataFilters {
            let requestLimit = predicate == nil ? limit ?? Int.max : Int.max
            fullTextIDs = snapshot.store.searchFTS(trimmed, limit: requestLimit)
            if fullTextIDs.count == requestLimit {
                if fullTextIDs.allSatisfy(currentFullTextHit) {
                    let page = snapshot.resolve(fullTextIDs, limit: limit, matching: eligible)
                    if page.count == requestLimit { return page }
                }
                fullTextIDs = snapshot.store.searchFTS(trimmed, limit: Int.max)
            }
            fullTextIDs = fullTextIDs.filter(currentFullTextHit)
        }

        let exactIDs = Set(fullTextIDs)
        var accepted = Set<UUID>()
        var ranking = FuzzySearch.Ranking<UUID>(parsed: parsed, limit: limit)
        func consider(_ candidate: ClipboardItem) -> Bool {
            if Task.isCancelled { return false }
            let item = snapshot.applyingPendingCount(to: candidate)
            guard eligible(item) else { return true }
            if exactIDs.contains(item.id) {
                accepted.insert(item.id)
            } else {
                ranking.consider(item, value: item.id)
            }
            return !ranking.isComplete
        }

        for item in snapshot.items {
            if !consider(item) { break }
        }
        if !ranking.isComplete && !Task.isCancelled {
            func considerStored(_ item: ClipboardItem) -> Bool {
                consider(snapshot.itemByID.additional[item.id] ?? item)
            }
            do {
                if let store = snapshot.store as? SQLiteHistoryStore {
                    try store.visitSearchCandidates(
                        excluding: snapshot.deletedIDs, hotOffsets: snapshot.itemByID.offsets,
                        rankingFor: predicate == nil ? parsed : nil, considerStored
                    )
                } else {
                    let excluded = snapshot.deletedIDs.union(snapshot.itemByID.offsets.keys)
                    try snapshot.store.visitSearchCandidates(excluding: excluded, considerStored)
                }
            } catch {
                logger.error("History scan failed: \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { return [] }
        let ordered = fullTextIDs.filter(accepted.contains) + ranking.results
        let selected = Array(ordered.prefix(limit ?? ordered.count))
        var results = snapshot.resolve(selected, limit: limit, matching: eligible)

        if !trimmed.isEmpty, !parsed.hasMetadataFilters, results.count < 3, results.count != limit,
           !snapshot.embeddingCache.isEmpty, SemanticSearchService.isLikelyEnglishQuery(trimmed) {
            let semantic = SemanticSearchService.shared.semanticSearch(
                query: trimmed,
                embeddings: snapshot.embeddingCache,
                itemByID: snapshot.itemByID
            )
            let matched = Set(results.map(\.id))
            for item in semantic where !matched.contains(item.id) && eligible(item) {
                results.append(item)
                if results.count == limit { break }
            }
        }
        return results
    }
}
