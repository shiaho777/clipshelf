import Foundation

struct ClipboardContentIndexKey: Hashable {
    let type: ClipboardItem.ItemType
    let content: ClipboardText
}

@MainActor
final class ClipboardHistoryIndex {
    private var offsets: [UUID: Int] = [:]
    private var headShift = 0
    private(set) var itemByID: [UUID: ClipboardItem] = [:]
    private(set) var unpinnedIDsByContentKey: [ClipboardContentIndexKey: Set<UUID>] = [:]
    private(set) var unpinnedImageIDsByHash: [String: Set<UUID>] = [:]
    private(set) var imageFileReferenceCounts: [String: Int] = [:]

    func rebuild(from items: [ClipboardItem]) {
        offsets.removeAll(keepingCapacity: true)
        itemByID.removeAll(keepingCapacity: true)
        unpinnedIDsByContentKey.removeAll(keepingCapacity: true)
        unpinnedImageIDsByHash.removeAll(keepingCapacity: true)
        imageFileReferenceCounts.removeAll(keepingCapacity: true)
        headShift = 0
        for (index, item) in items.enumerated() {
            offsets[item.id] = index
            addToLookups(item)
        }
    }

    func rebuildPositions(_ items: [ClipboardItem]) {
        headShift = 0
        offsets.removeAll(keepingCapacity: true)
        for (index, item) in items.enumerated() { offsets[item.id] = index }
    }

    func index(for id: UUID, items: [ClipboardItem]) -> Int? {
        guard let offset = offsets[id], let item = itemByID[id] else { return nil }
        let position = item.isPinned ? offset : offset + headShift
        if items.indices.contains(position), items[position].id == id { return position }
        rebuild(from: items)
        return offsets[id]
    }

    func didRemove(at index: Int, from items: [ClipboardItem], pinnedCount: Int) {
        if index < pinnedCount {
            rebuildPositions(items)
        } else if index - pinnedCount < items.count - index {
            headShift -= 1
            for i in pinnedCount..<index { offsets[items[i].id] = i - headShift }
        } else {
            for i in index..<items.count { offsets[items[i].id] = i - headShift }
        }
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let item = itemByID.removeValue(forKey: id), offsets.removeValue(forKey: id) != nil else { continue }
            removeUnpinnedLookup(item)
            if let fileName = item.imageFileName,
               let count = imageFileReferenceCounts[fileName] {
                if count <= 1 {
                    imageFileReferenceCounts.removeValue(forKey: fileName)
                } else {
                    imageFileReferenceCounts[fileName] = count - 1
                }
            }
        }
    }

    func insert(_ item: ClipboardItem, at index: Int, items: [ClipboardItem], pinnedCount: Int) {
        if !item.isPinned && index == pinnedCount {
            headShift += 1
            offsets[item.id] = index - headShift
        } else {
            rebuildPositions(items)
        }
        addToLookups(item)
    }

    func update(_ item: ClipboardItem, at index: Int) {
        remove(ids: [item.id])
        offsets[item.id] = item.isPinned ? index : index - headShift
        addToLookups(item)
    }

    private func addToLookups(_ item: ClipboardItem) {
        itemByID[item.id] = item
        indexUnpinnedLookup(item)
        if let fileName = item.imageFileName {
            imageFileReferenceCounts[fileName, default: 0] += 1
        }
    }

    func setItem(_ item: ClipboardItem) {
        itemByID[item.id] = item
    }

    func setUseCount(_ useCount: Int, for id: UUID) {
        itemByID[id]?.useCount = useCount
    }

    func hasOtherImageReferences(for fileName: String?) -> Bool {
        guard let fileName else { return false }
        return (imageFileReferenceCounts[fileName] ?? 0) > 0
    }

    private func indexUnpinnedLookup(_ item: ClipboardItem) {
        guard !item.isPinned else { return }
        switch item.type {
        case .text, .richText, .fileURL:
            unpinnedIDsByContentKey[ClipboardContentIndexKey(type: item.type, content: item.text), default: []].insert(item.id)
        case .image:
            if let hash = item.imageHash {
                unpinnedImageIDsByHash[hash, default: []].insert(item.id)
            }
        }
    }

    private func removeUnpinnedLookup(_ item: ClipboardItem) {
        guard !item.isPinned else { return }
        switch item.type {
        case .text, .richText, .fileURL:
            let key = ClipboardContentIndexKey(type: item.type, content: item.text)
            unpinnedIDsByContentKey[key]?.remove(item.id)
            if unpinnedIDsByContentKey[key]?.isEmpty == true {
                unpinnedIDsByContentKey.removeValue(forKey: key)
            }
        case .image:
            if let hash = item.imageHash {
                unpinnedImageIDsByHash[hash]?.remove(item.id)
                if unpinnedImageIDsByHash[hash]?.isEmpty == true {
                    unpinnedImageIDsByHash.removeValue(forKey: hash)
                }
            }
        }
    }
}
