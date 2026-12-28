import Foundation
import CoreSpotlight
import UniformTypeIdentifiers
import os

@MainActor
final class SpotlightIndexService {
    static let shared = SpotlightIndexService()

    private let domainID = "com.clipshelf.clipboardHistory"
    private let index = CSSearchableIndex.default()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf",
                                category: "Spotlight")
    private var pendingItems: [UUID: ClipboardItem] = [:]
    private var pendingWork: DispatchWorkItem?

    private init() {}

    func indexItems(_ items: [ClipboardItem]) {
        let entries = items.compactMap { item -> ClipboardItem? in
            guard !item.isSensitive else { return nil }
            var entry = item
            entry.rtfData = nil
            entry.imageData = nil
            return entry
        }
        guard !entries.isEmpty else { return }
        let domainID = domainID
        let index = index
        let logger = logger
        Task.detached(priority: .background) {
            do {
                for start in stride(from: 0, to: entries.count, by: 64) {
                    let batch = entries[start..<min(entries.count, start + 64)]
                    let searchItems = batch.map { Self.makeSearchableItem($0, domainID: domainID) }
                    try await index.indexSearchableItems(searchItems)
                }
            } catch {
                await MainActor.run {
                    logger.error("Spotlight batch index failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func indexItem(_ item: ClipboardItem) {
        guard !item.isSensitive else { return }
        var entry = item
        entry.rtfData = nil
        entry.imageData = nil
        pendingItems[item.id] = entry
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !pendingItems.isEmpty else { return }
            let items = Array(self.pendingItems.values)
            self.pendingItems.removeAll(keepingCapacity: true)
            self.indexItems(items)
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func deindexItem(id: UUID) {
        deindexItems(ids: [id])
    }

    func deindexItems(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            pendingItems.removeValue(forKey: id)
        }
        Task.detached(priority: .background) { [weak self] in
            guard let self else { return }
            do {
                try await self.index.deleteSearchableItems(withIdentifiers: ids.map(\.uuidString))
            } catch {
                await MainActor.run {
                    self.logger.error("Spotlight deindex failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func deindexAll() {
        pendingItems.removeAll(keepingCapacity: true)
        pendingWork?.cancel()
        pendingWork = nil
        Task.detached(priority: .background) { [weak self] in
            guard let self else { return }
            do {
                try await self.index.deleteSearchableItems(withDomainIdentifiers: [self.domainID])
            } catch {
                await MainActor.run {
                    self.logger.error("Spotlight deindex all failed: \(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated private static func makeSearchableItem(_ item: ClipboardItem, domainID: String) -> CSSearchableItem {
        let attributeSet = CSSearchableItemAttributeSet(contentType: .text)

        let typeLabel: String
        switch item.type {
        case .text:    typeLabel = "Text"
        case .richText: typeLabel = "Rich Text"
        case .image:   typeLabel = "Image"
        case .fileURL: typeLabel = "File"
        }
        attributeSet.title = item.sourceAppName.map { "\($0) — \(typeLabel)" } ?? typeLabel

        let body: String
        if item.type == .image {
            body = item.ocrText ?? ""
        } else if item.type == .fileURL {
            body = item.content
        } else {
            body = String(item.content.prefix(1000))
        }
        attributeSet.textContent = body
        attributeSet.contentDescription = String(body.prefix(200))

        attributeSet.addedDate = item.timestamp
        attributeSet.metadataModificationDate = item.timestamp

        if let appName = item.sourceAppName {
            attributeSet.authorNames = [appName]
        }

        return CSSearchableItem(
            uniqueIdentifier: item.id.uuidString,
            domainIdentifier: domainID,
            attributeSet: attributeSet
        )
    }
}
