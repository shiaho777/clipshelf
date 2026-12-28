import Foundation

@MainActor
final class ClipboardEmbeddingCache {
    private(set) var vectors: [UUID: [Float32]] = [:]
    private var order: [UUID] = []
    private let capacity = 8_000
    private var pending: [UUID: ClipboardText] = [:]
    private var queue: [UUID] = []
    private var generation = 0
    private var active: (id: UUID, task: Task<Void, Never>)?

    var pendingCount: Int { pending.count + (active == nil ? 0 : 1) }

    deinit { active?.task.cancel() }

    func warm(_ items: [ClipboardItem], in history: ClipboardHistoryStore) {
        guard let store = history as? SQLiteHistoryStore else { return }
        reset()
        let loaded = store.loadEmbeddings(limit: ClipboardEmbeddingPolicy.startupWarmLimit)
        for item in items where ClipboardEmbeddingPolicy.isEligible(item) {
            if let vector = loaded[item.id] {
                vectors[item.id] = vector
                order.append(item.id)
            }
        }
        for item in ClipboardEmbeddingPolicy.startupWarmItems(from: items).reversed()
            where vectors[item.id] == nil && ClipboardEmbeddingPolicy.isEligible(item) {
            enqueue(item)
        }
        advance(store)
    }

    func schedule(_ item: ClipboardItem, in history: ClipboardHistoryStore) {
        guard ClipboardEmbeddingPolicy.isEligible(item), let store = history as? SQLiteHistoryStore,
              vectors[item.id] == nil else { return }
        if active?.id == item.id && active?.task.isCancelled == false { return }
        enqueue(item)
        advance(store)
    }

    private func reset() {
        generation &+= 1
        active?.task.cancel()
        active = nil
        pending.removeAll()
        queue.removeAll()
        vectors.removeAll()
        order.removeAll()
    }

    func retainOnly(_ ids: Set<UUID>) {
        var stale = Set(vectors.keys).union(pending.keys)
        if let active { stale.insert(active.id) }
        remove(stale.subtracting(ids))
    }

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if let active, ids.contains(active.id) { active.task.cancel() }
        var changed = false
        for id in ids {
            pending.removeValue(forKey: id)
            if vectors.removeValue(forKey: id) != nil { changed = true }
        }
        if pending.isEmpty {
            queue.removeAll()
        } else if queue.count > pending.count * 2 + 64 {
            queue.removeAll { pending[$0] == nil }
        }
        if changed { order.removeAll { ids.contains($0) } }
    }

    private func enqueue(_ item: ClipboardItem) {
        if pending.updateValue(item.text, forKey: item.id) == nil { queue.append(item.id) }
    }

    private func advance(_ store: SQLiteHistoryStore) {
        guard active == nil else { return }
        while let id = queue.popLast() {
            guard let text = pending.removeValue(forKey: id) else { continue }
            let version = generation
            let task = Task<Void, Never>.detached(priority: .utility) { [weak self] in
                let vector: [Float32]? = autoreleasepool {
                    guard !Task.isCancelled else { return nil }
                    let content = text.value
                    guard let result = SemanticSearchService.shared.computeEmbedding(for: content),
                          !Task.isCancelled, store.saveEmbedding(result, for: id, matching: content) else { return nil }
                    return result
                }
                await self?.finish(id, vector: vector, store: store, version: version)
            }
            active = (id, task)
            return
        }
    }

    private func finish(_ id: UUID, vector: [Float32]?, store: SQLiteHistoryStore, version: Int) {
        guard generation == version else { return }
        active = nil
        if !Task.isCancelled, let vector {
            vectors[id] = vector
            order.append(id)
            if order.count > capacity { vectors.removeValue(forKey: order.removeFirst()) }
        }
        advance(store)
    }
}
