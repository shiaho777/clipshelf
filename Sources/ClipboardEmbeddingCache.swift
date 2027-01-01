import Foundation

final class ClipboardVector: Sendable {
    private enum Storage: Sendable {
        case array([Float32])
        case mapped(Data)
    }

    private let storage: Storage

    init(_ vector: [Float32]) {
        storage = .array(vector)
    }

    private init(mapped bytes: Data) {
        storage = .mapped(bytes)
    }

    var isMapped: Bool {
        if case .mapped = storage { return true }
        return false
    }

    func withValues<T>(_ read: (UnsafeBufferPointer<Float32>) -> T) -> T {
        switch storage {
        case .array(let values):
            return values.withUnsafeBufferPointer(read)
        case .mapped(let bytes):
            return bytes.withUnsafeBytes { read($0.bindMemory(to: Float32.self)) }
        }
    }

    static func mappedBatch(_ vectors: [ClipboardVector]) -> [ClipboardVector]? {
        guard !vectors.isEmpty, let file = tmpfile() else { return nil }
        defer { fclose(file) }
        var lengths = [Int]()
        lengths.reserveCapacity(vectors.count)
        var size = 0
        for vector in vectors {
            let length = vector.withValues { values -> Int in
                let length = values.count * MemoryLayout<Float32>.stride
                guard length > 16, let base = values.baseAddress else { return 0 }
                return fwrite(base, 1, length, file) == length ? length : 0
            }
            guard length > 0 else { return nil }
            lengths.append(length)
            size += length
        }
        guard fflush(file) == 0,
              let base = mmap(nil, size, PROT_READ, MAP_PRIVATE, fileno(file), 0),
              base != MAP_FAILED else { return nil }
        let bytes = Data(bytesNoCopy: base, count: size, deallocator: .unmap)
        var offset = 0
        return lengths.map { length in
            defer { offset += length }
            return ClipboardVector(mapped: bytes[offset..<(offset + length)])
        }
    }
}

@MainActor
final class ClipboardEmbeddingCache {
    private(set) var vectors: [UUID: ClipboardVector] = [:]
    private var packing: Task<Void, Never>?
    private var unmappedCount = 0
    private var order: [UUID] = []
    private let capacity = 8_000
    private var pending: [UUID: ClipboardText] = [:]
    private var queue: [UUID] = []
    private var generation = 0
    private var active: (id: UUID, task: Task<Void, Never>)?

    var pendingCount: Int { pending.count + (active == nil ? 0 : 1) }

    deinit {
        active?.task.cancel()
        packing?.cancel()
    }

    func compactIfNeeded() {
        guard unmappedCount >= 64, packing == nil else { return }
        let version = generation
        let snapshot = vectors
        packing = Task { [weak self] in
            let replacements: [(UUID, ClipboardVector, ClipboardVector)] = await ClipboardSearchService.inBackground(priority: .utility) {
                var replacements: [(UUID, ClipboardVector, ClipboardVector)] = []
                let pairs = Array(snapshot.lazy.filter { !$0.value.isMapped })
                for start in stride(from: 0, to: pairs.count, by: 128) {
                    guard !Task.isCancelled else { return [] }
                    let batch = pairs[start..<min(start + 128, pairs.count)]
                    guard let mapped = ClipboardVector.mappedBatch(batch.map(\.value)) else { break }
                    replacements.append(contentsOf: zip(batch, mapped).map { ($0.0.key, $0.0.value, $0.1) })
                }
                return replacements
            }
            guard let self, generation == version else { return }
            packing = nil
            for (id, previous, replacement) in replacements where vectors[id] === previous {
                vectors[id] = replacement
                unmappedCount -= 1
            }
        }
    }

    func warm(_ items: [ClipboardItem], in history: ClipboardHistoryStore) {
        guard let store = history as? SQLiteHistoryStore else { return }
        reset()
        let loaded = store.loadEmbeddings(limit: ClipboardEmbeddingPolicy.startupWarmLimit)
        for item in items where ClipboardEmbeddingPolicy.isEligible(item) {
            if let vector = loaded[item.id] {
                vectors[item.id] = ClipboardVector(vector)
                unmappedCount += 1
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
        packing?.cancel()
        packing = nil
        unmappedCount = 0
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
            if let removed = vectors.removeValue(forKey: id) {
                if !removed.isMapped { unmappedCount -= 1 }
                changed = true
            }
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

    private func advance(_ store: SQLiteHistoryStore, reusing previous: ClipboardEmbeddingPolicy.Segments = .init()) {
        guard active == nil else { return }
        while let id = queue.popLast() {
            guard let text = pending.removeValue(forKey: id) else { continue }
            let version = generation
            let task = Task<Void, Never>.detached(priority: .utility) { [weak self] in
                var segments = previous
                let vector: [Float32]? = autoreleasepool {
                    guard !Task.isCancelled else { return nil }
                    let content = text.value
                    guard let result = SemanticSearchService.shared.computeEmbedding(for: content, reusing: &segments),
                          !Task.isCancelled, store.saveEmbedding(result, for: id, matching: content) else { return nil }
                    return result
                }
                await self?.finish(id, vector: vector, store: store, version: version, segments: segments)
            }
            active = (id, task)
            return
        }
        compactIfNeeded()
    }

    private func finish(_ id: UUID, vector: [Float32]?, store: SQLiteHistoryStore, version: Int, segments: ClipboardEmbeddingPolicy.Segments) {
        guard generation == version else { return }
        active = nil
        if !Task.isCancelled, let vector {
            vectors[id] = ClipboardVector(vector)
            unmappedCount += 1
            order.append(id)
            if order.count > capacity, let evicted = vectors.removeValue(forKey: order.removeFirst()), !evicted.isMapped {
                unmappedCount -= 1
            }
            if unmappedCount >= 512 { compactIfNeeded() }
        }
        advance(store, reusing: segments)
    }
}
