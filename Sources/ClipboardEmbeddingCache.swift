import Foundation

@MainActor
final class ClipboardEmbeddingCache {
    private(set) var vectors: [UUID: [Float32]] = [:]
    private var order: [UUID] = []
    private let capacity = 8_000

    func warm(_ items: [ClipboardItem], in history: ClipboardHistoryStore) {
        guard let store = history as? SQLiteHistoryStore else { return }
        vectors = store.loadEmbeddings(limit: ClipboardEmbeddingPolicy.startupWarmLimit)
        order = Array(vectors.keys)
        request(ClipboardEmbeddingPolicy.startupWarmItems(from: items), store: store)
    }

    func schedule(_ item: ClipboardItem, in history: ClipboardHistoryStore) {
        guard ClipboardEmbeddingPolicy.isEligible(item), let store = history as? SQLiteHistoryStore else { return }
        request([item], store: store)
    }

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var changed = false
        for id in ids {
            if vectors.removeValue(forKey: id) != nil { changed = true }
        }
        if changed { order.removeAll { ids.contains($0) } }
    }

    private func request(_ items: [ClipboardItem], store: SQLiteHistoryStore) {
        let candidates = items.compactMap { item -> (id: UUID, content: ClipboardText)? in
            guard vectors[item.id] == nil, ClipboardEmbeddingPolicy.isEligible(item) else { return nil }
            return (item.id, item.text)
        }
        SemanticSearchService.scheduleEmbeddingBatch(candidates, store: store) { [weak self] fresh in
            guard let self else { return }
            for (id, vector) in fresh {
                if self.vectors.updateValue(vector, forKey: id) == nil { self.order.append(id) }
            }
            let overflow = self.order.count - self.capacity
            if overflow > 0 {
                for id in self.order.prefix(overflow) { self.vectors.removeValue(forKey: id) }
                self.order.removeFirst(overflow)
            }
        }
    }
}
