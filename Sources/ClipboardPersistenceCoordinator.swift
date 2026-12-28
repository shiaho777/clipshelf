import Foundation
import os

final class SensitiveFailureReporter {
    var handler: (() -> Void)?

    func report() {
        DispatchQueue.main.async { [handler] in handler?() }
    }
}

final class ClipboardPersistenceCoordinator {
    private let historyStore: ClipboardHistoryStore
    private let logger: Logger
    private let incrementalQueue: DispatchQueue
    private let snapshotScheduler: PersistenceScheduler<[ClipboardItem]>
    private let usageSnapshotScheduler: PersistenceScheduler<[ClipboardItem]>
    private var pendingUseCountPersistByID: [UUID: Int] = [:]
    private var savingUseCounts: [UUID: Int] = [:]
    private var pendingUseCountFlushWork: DispatchWorkItem?
    private let useCountDebounce: TimeInterval
    private let sensitiveFailureReporter = SensitiveFailureReporter()
    var onSensitivePersistFailure: (() -> Void)? {
        get { sensitiveFailureReporter.handler }
        set { sensitiveFailureReporter.handler = newValue }
    }

    init(
        historyStore: ClipboardHistoryStore,
        logger: Logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "Persistence"),
        useCountDebounce: TimeInterval = 0.5,
        snapshotDebounce: TimeInterval = 0.2,
        usageSnapshotDebounce: TimeInterval = 1.5
    ) {
        self.historyStore = historyStore
        self.logger = logger
        self.useCountDebounce = useCountDebounce
        let queue = DispatchQueue(label: "ClipShelf.persistence", qos: .utility)
        self.incrementalQueue = DispatchQueue(label: "ClipShelf.incrementalPersistence", qos: .utility)
        let store = historyStore
        let log = logger
        let reporter = sensitiveFailureReporter
        let persistBlock: ([ClipboardItem]) -> Void = { items in
            do {
                _ = try store.saveItems(items)
            } catch {
                log.error("Failed to save clipboard history: \(error.localizedDescription)")
                if items.contains(where: { $0.isSensitive }) {
                    reporter.report()
                }
            }
        }
        self.snapshotScheduler = PersistenceScheduler(queue: queue, debounce: snapshotDebounce, persist: persistBlock)
        self.usageSnapshotScheduler = PersistenceScheduler(queue: queue, debounce: usageSnapshotDebounce, persist: persistBlock)
    }

    func upsert(_ item: ClipboardItem, onPersisted: (@MainActor (UUID, Bool) -> Void)? = nil) {
        let store = historyStore
        let log = logger
        let reporter = sensitiveFailureReporter
        incrementalQueue.async {
            do {
                let persisted = try store.upsertItem(item)
                if let onPersisted {
                    DispatchQueue.main.async { [id = item.id] in onPersisted(id, persisted) }
                }
            } catch {
                log.error("Failed to upsert clipboard item: \(error.localizedDescription)")
                if item.isSensitive {
                    reporter.report()
                }
            }
        }
    }

    func delete(ids: Set<UUID>, onCommitted: (@MainActor () -> Void)? = nil) {
        guard !ids.isEmpty else { return }
        let store = historyStore
        let log = logger
        incrementalQueue.async {
            do {
                if try store.deleteItems(ids: ids), store is SQLiteHistoryStore, let onCommitted {
                    DispatchQueue.main.async { onCommitted() }
                }
            } catch {
                log.error("Failed to delete clipboard items: \(error.localizedDescription)")
            }
        }
    }

    var pendingUseCounts: [UUID: Int] {
        if savingUseCounts.isEmpty { return pendingUseCountPersistByID }
        if pendingUseCountPersistByID.isEmpty { return savingUseCounts }
        return savingUseCounts.merging(pendingUseCountPersistByID) { _, latest in latest }
    }

    func pendingUseCount(for id: UUID) -> Int? {
        pendingUseCountPersistByID[id] ?? savingUseCounts[id]
    }

    func scheduleUseCount(id: UUID, useCount: Int) {
        pendingUseCountPersistByID[id] = useCount
        guard pendingUseCountFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flushUseCounts()
        }
        pendingUseCountFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + useCountDebounce, execute: work)
    }

    func flushUseCounts() {
        let pending = pendingUseCountPersistByID
        pendingUseCountPersistByID.removeAll()
        pendingUseCountFlushWork = nil
        guard !pending.isEmpty else { return }
        let store = historyStore
        let log = logger
        savingUseCounts.merge(pending) { _, latest in latest }
        incrementalQueue.async { [weak self] in
            defer {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    for (id, value) in pending where self.savingUseCounts[id] == value {
                        self.savingUseCounts.removeValue(forKey: id)
                    }
                    if self.savingUseCounts.isEmpty { self.savingUseCounts.removeAll() }
                }
            }
            do { _ = try store.updateUseCounts(pending) }
            catch { log.error("Failed to update clipboard item use counts: \(error.localizedDescription)") }
        }
    }

    func scheduleSnapshot(_ items: [ClipboardItem], immediately: Bool) {
        if immediately {
            snapshotScheduler.flush(items)
        } else {
            usageSnapshotScheduler.cancel()
            snapshotScheduler.schedule(items)
        }
    }

    func scheduleUsageSnapshot(_ items: [ClipboardItem]) {
        guard !snapshotScheduler.hasPending else { return }
        usageSnapshotScheduler.schedule(items)
    }

    func flushAll(items: [ClipboardItem]) {
        pendingUseCountFlushWork?.cancel()
        flushUseCounts()
        waitForIncrementalIdle()
        usageSnapshotScheduler.cancel()
        snapshotScheduler.flush(items)
    }

    @MainActor
    func drainForTransfer() async {
        pendingUseCountFlushWork?.cancel()
        flushUseCounts()
        await withCheckedContinuation { continuation in
            incrementalQueue.async { [snapshotScheduler, usageSnapshotScheduler] in
                snapshotScheduler.flushPending()
                usageSnapshotScheduler.flushPending()
                continuation.resume()
            }
        }
    }

    func waitForIncrementalIdle() {
        incrementalQueue.sync {}
    }
}
