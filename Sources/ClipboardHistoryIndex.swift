import Foundation

struct ClipboardContentIndexKey: Hashable {
    let type: ClipboardItem.ItemType
    let content: ClipboardText
}

struct ClipboardItemLookup: Sendable {
    let items: [ClipboardItem]
    let offsets: [UUID: Int]
    let headShift: Int
    let additional: [UUID: ClipboardItem]

    var count: Int { offsets.count + additional.count }

    func index(for id: UUID) -> Int? {
        guard let offset = offsets[id] else { return nil }
        let shifted = offset + headShift
        if items.indices.contains(shifted), items[shifted].id == id { return shifted }
        if shifted != offset, items.indices.contains(offset), items[offset].id == id { return offset }
        return nil
    }

    subscript(id: UUID) -> ClipboardItem? {
        if let position = index(for: id) { return items[position] }
        return additional[id]
    }
}

struct ClipboardDuplicateIndex<Key: Hashable> {
    private var first: [Key: UUID] = [:]
    private var others: [Key: Set<UUID>] = [:]

    subscript(key: Key) -> Set<UUID>? {
        guard let id = first[key] else { return nil }
        var ids = others[key] ?? []
        ids.insert(id)
        return ids
    }

    mutating func insert(_ id: UUID, for key: Key) {
        if let existing = first[key] {
            if existing != id { others[key, default: []].insert(id) }
        } else {
            first[key] = id
        }
    }

    mutating func remove(_ id: UUID, for key: Key) {
        if first[key] == id {
            first[key] = others[key]?.popFirst()
        } else {
            others[key]?.remove(id)
        }
        if others[key]?.isEmpty == true { others[key] = nil }
    }

    mutating func reset(for count: Int) {
        first.removeAll(keepingCapacity: first.capacity <= count * 2)
        others.removeAll()
    }
}

@MainActor
final class ClipboardHistoryIndex {
    private var offsets: [UUID: Int] = [:]
    private var headShift = 0
    private(set) var additional: [UUID: ClipboardItem] = [:]
    private(set) var unpinnedIDsByContentKey = ClipboardDuplicateIndex<ClipboardContentIndexKey>()
    private(set) var unpinnedImageIDsByHash = ClipboardDuplicateIndex<String>()
    private(set) var imageFileReferenceCounts: [String: Int] = [:]

    func rebuild(from items: [ClipboardItem]) {
        offsets.removeAll(keepingCapacity: offsets.capacity <= items.count * 2)
        offsets.reserveCapacity(items.count)
        additional.removeAll()
        unpinnedIDsByContentKey.reset(for: items.count)
        unpinnedImageIDsByHash.reset(for: items.count)
        imageFileReferenceCounts.removeAll(keepingCapacity: imageFileReferenceCounts.capacity <= items.count * 2)
        headShift = 0
        for (index, item) in items.enumerated() {
            offsets[item.id] = index
            addToLookups(item)
        }
    }

    func rebuildPositions(_ items: [ClipboardItem]) {
        headShift = 0
        offsets.removeAll(keepingCapacity: offsets.capacity <= items.count * 2)
        offsets.reserveCapacity(items.count)
        for (index, item) in items.enumerated() { offsets[item.id] = index }
    }

    func lookup(in items: [ClipboardItem]) -> ClipboardItemLookup {
        ClipboardItemLookup(items: items, offsets: offsets, headShift: headShift, additional: additional)
    }

    func index(for id: UUID, items: [ClipboardItem]) -> Int? {
        let position = lookup(in: items).index(for: id)
        if position != nil || offsets[id] == nil { return position }
        rebuildPositions(items)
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

    func remove(_ removed: [ClipboardItem]) {
        for item in removed {
            additional.removeValue(forKey: item.id)
            guard offsets.removeValue(forKey: item.id) != nil else { continue }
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

    private func addToLookups(_ item: ClipboardItem) {
        additional.removeValue(forKey: item.id)
        indexUnpinnedLookup(item)
        if let fileName = item.imageFileName {
            imageFileReferenceCounts[fileName, default: 0] += 1
        }
    }

    func replaceText(of previous: ClipboardItem, with edited: ClipboardItem) {
        removeUnpinnedLookup(previous)
        indexUnpinnedLookup(edited)
    }

    func setAdditional(_ item: ClipboardItem) {
        guard offsets[item.id] == nil else { return }
        additional[item.id] = item
    }

    func discardAdditional(_ id: UUID) {
        additional[id] = nil
    }

    func setUseCount(_ useCount: Int, for id: UUID) {
        additional[id]?.useCount = useCount
    }

    func hasOtherImageReferences(for fileName: String?) -> Bool {
        guard let fileName else { return false }
        return (imageFileReferenceCounts[fileName] ?? 0) > 0
    }

    private func indexUnpinnedLookup(_ item: ClipboardItem) {
        guard !item.isPinned else { return }
        switch item.type {
        case .text, .richText, .fileURL:
            unpinnedIDsByContentKey.insert(item.id, for: ClipboardContentIndexKey(type: item.type, content: item.text))
        case .image:
            if let hash = item.imageHash {
                unpinnedImageIDsByHash.insert(item.id, for: hash)
            }
        }
    }

    private func removeUnpinnedLookup(_ item: ClipboardItem) {
        guard !item.isPinned else { return }
        switch item.type {
        case .text, .richText, .fileURL:
            let key = ClipboardContentIndexKey(type: item.type, content: item.text)
            unpinnedIDsByContentKey.remove(item.id, for: key)
        case .image:
            if let hash = item.imageHash {
                unpinnedImageIDsByHash.remove(item.id, for: hash)
            }
        }
    }
}
