import Foundation

final class PersistenceScheduler<T> {
    private let queue: DispatchQueue
    private let debounce: TimeInterval
    private let persist: (T) -> Void
    private let lock = NSLock()
    private var pending: (id: UUID, value: T, work: DispatchWorkItem)?

    init(
        queue: DispatchQueue = DispatchQueue(label: "PersistenceScheduler", qos: .utility),
        debounce: TimeInterval = 0.2,
        persist: @escaping (T) -> Void
    ) {
        self.queue = queue
        self.debounce = debounce
        self.persist = persist
    }

    func schedule(_ value: T) {
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            self?.persistPending(id)
        }
        lock.withLock {
            pending?.work.cancel()
            pending = (id, value, work)
        }
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    private func persistPending(_ id: UUID) {
        let value: T? = lock.withLock {
            guard let current = pending, current.id == id else { return nil }
            pending = nil
            return current.value
        }
        if let value { persist(value) }
    }

    func flush(_ value: T) {
        cancel()
        queue.sync { persist(value) }
    }

    func flushPending() {
        queue.sync {
            if let id = lock.withLock({ pending?.id }) { persistPending(id) }
        }
    }

    func cancel() {
        lock.withLock {
            pending?.work.cancel()
            pending = nil
        }
    }

    var hasPending: Bool {
        lock.withLock { pending != nil }
    }
}

extension PersistenceScheduler: @unchecked Sendable where T: Sendable {}
