import Foundation
import SwiftUI

@MainActor
final class PasteQueue: ObservableObject {
    static let shared = PasteQueue()

    private var storage: [ClipboardItem?] = []
    var queue: [ClipboardItem] { pendingItems }
    private var headIndex: Int = 0

    @Published var stackMode: Bool = false {
        didSet {
            guard oldValue != stackMode else { return }
            NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
        }
    }

    var isActive: Bool { headIndex < storage.count }
    var remaining: Int { storage.count - headIndex }

    func enqueue(_ items: [ClipboardItem]) {
        guard !items.isEmpty else { return }
        objectWillChange.send()
        storage.append(contentsOf: items.lazy.map { $0.materializingRichText() })
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
    }

    func enqueue(_ item: ClipboardItem) {
        objectWillChange.send()
        storage.append(item.materializingRichText())
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
    }

    func dequeueNext() -> ClipboardItem? {
        guard headIndex < storage.count else { return nil }
        objectWillChange.send()
        let item = storage[headIndex]
        storage[headIndex] = nil
        headIndex += 1
        compactStorageIfNeeded()
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
        return item
    }

    func requeueFront(_ item: ClipboardItem) {
        objectWillChange.send()
        if headIndex > 0 {
            headIndex -= 1
            storage[headIndex] = item.materializingRichText()
        } else {
            storage.insert(item.materializingRichText(), at: 0)
        }
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
    }

    func clear() {
        objectWillChange.send()
        storage.removeAll()
        headIndex = 0
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
    }

    var pendingItems: [ClipboardItem] {
        guard headIndex < storage.count else { return [] }
        return storage[headIndex...].compactMap { $0 }
    }

    func pendingItemsPrefix(_ count: Int) -> [ClipboardItem] {
        let boundedCount = max(0, min(count, remaining))
        guard boundedCount > 0 else { return [] }
        let end = headIndex + boundedCount
        return storage[headIndex..<end].compactMap { $0 }
    }

    func remove(at pendingIndex: Int) {
        guard pendingIndex >= 0, pendingIndex < remaining else { return }
        let actual = headIndex + pendingIndex
        objectWillChange.send()
        storage.remove(at: actual)
        compactStorageIfNeeded()
        NotificationCenter.default.post(name: .pasteQueueChanged, object: nil)
    }

    private func compactStorageIfNeeded() {
        if headIndex == storage.count {
            storage.removeAll()
            headIndex = 0
        } else if headIndex >= 16 && headIndex * 2 >= storage.count {
            storage = Array(storage[headIndex...])
            headIndex = 0
        }
    }
}

extension Notification.Name {
    static let pasteQueueChanged = Notification.Name("PasteQueueChanged")
}
