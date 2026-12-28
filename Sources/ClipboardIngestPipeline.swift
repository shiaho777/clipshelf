import Foundation

@MainActor
final class ClipboardIngestPipeline {
    private let ruleEngine: ClipboardRuleEngine
    private let onStore: (CapturedContent, Bool, Date?, Bool) -> Void
    private var tail: Task<Void, Never>?

    init(
        ruleEngine: ClipboardRuleEngine,
        onStore: @escaping (CapturedContent, Bool, Date?, Bool) -> Void
    ) {
        self.ruleEngine = ruleEngine
        self.onStore = onStore
    }

    func handle(_ content: CapturedContent) {
        let previous = tail
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, let record = await self.resolve(content) else { return }
            self.onStore(record.content, record.sensitive, record.expiry, record.pin)
        }
        tail = task
    }

    func resolve(_ content: CapturedContent) async -> (content: CapturedContent, sensitive: Bool, expiry: Date?, pin: Bool)? {
        switch await ruleEngine.process(content) {
        case .store(let result):
            return (result, false, nil, false)
        case .storeSensitive(let result, let ttl, let pin):
            return (result, true, ttl.map { Date().addingTimeInterval(Double($0)) }, pin)
        case .discard:
            return nil
        case .pin(let result):
            return (result, false, nil, true)
        }
    }

    func drain(timeout: TimeInterval = 2.0) async {
        guard let pending = tail else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await pending.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }
}
