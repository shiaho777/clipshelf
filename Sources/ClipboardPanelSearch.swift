import Foundation
import Combine

enum FilterType: Equatable, Hashable {
    case all, text, image
    case app(bundleID: String, name: String)

    static var staticCases: [FilterType] { [.all, .text, .image] }

    var key: String {
        switch self {
        case .all: return "filter.all"
        case .text: return "filter.text"
        case .image: return "filter.image"
        case .app(_, let name): return name
        }
    }

    var isAppFilter: Bool {
        if case .app = self { return true }
        return false
    }

    func matches(_ item: ClipboardItem) -> Bool {
        switch self {
        case .all: return true
        case .text: return item.type == .text || item.type == .richText || item.type == .fileURL
        case .image: return item.type == .image
        case .app(let bundleID, _): return item.sourceBundleID == bundleID
        }
    }
}

struct IndexedClipboardItems: RandomAccessCollection {
    let items: [ClipboardItem]
    var startIndex: Int { items.startIndex }
    var endIndex: Int { items.endIndex }

    subscript(position: Int) -> (offset: Int, element: ClipboardItem) {
        (position, items[position])
    }
}

struct ClipboardListPage {
    let items: [ClipboardItem]
    let hasMore: Bool
}

enum ClipboardListPaginator {
    static func page(
        from items: [ClipboardItem],
        visibleCount: Int,
        where predicate: (ClipboardItem) -> Bool
    ) -> ClipboardListPage {
        guard visibleCount > 0 else {
            return ClipboardListPage(items: [], hasMore: items.contains(where: predicate))
        }
        var page: [ClipboardItem] = []
        page.reserveCapacity(visibleCount)
        for item in items where predicate(item) {
            if page.count == visibleCount {
                return ClipboardListPage(items: page, hasMore: true)
            }
            page.append(item)
        }
        return ClipboardListPage(items: page, hasMore: false)
    }
}

@MainActor
final class ClipboardPanelSearch: ObservableObject {
    @Published private(set) var page = Page(items: [], hasMore: false, totalCount: 0, highlights: [:])
    @Published private(set) var isSearching = false
    private var pending: Task<Void, Never>?
    private var visibleCount = renderPageSize

    func cancel() {
        pending?.cancel()
        pending = nil
        isSearching = false
    }

    func update(
        snapshot: ClipboardSearchService.Snapshot, text: String, filter: FilterType,
        reset: Bool = false, loadMore: Bool = false, debounce: Bool = false,
        onUpdate: @escaping (Page) -> Void
    ) {
        cancel()
        if reset { visibleCount = Self.renderPageSize }
        if loadMore { visibleCount += Self.renderPageSize }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = visibleCount
        if query.isEmpty && filter == .all {
            page = Self.computePage(snapshot: snapshot, query: query, filter: filter, visibleCount: count)
            onUpdate(page)
            return
        }
        isSearching = true
        if reset { page = Page(items: [], hasMore: false, totalCount: 0, highlights: [:]) }
        pending = Task { [weak self] in
            if debounce { try? await Task.sleep(nanoseconds: 150_000_000) }
            guard !Task.isCancelled else { return }
            let result = await ClipboardSearchService.inBackground {
                Self.computePage(snapshot: snapshot, query: query, filter: filter, visibleCount: count)
            }
            guard !Task.isCancelled, let self else { return }
            self.page = result
            self.pending = nil
            self.isSearching = false
            onUpdate(result)
        }
    }

    static func appFilters(from items: [ClipboardItem]) -> [FilterType] {
        var seen = Set<String>()
        var filters: [FilterType] = []
        for item in items {
            guard let bid = item.sourceBundleID, let name = item.sourceAppName, !seen.contains(bid) else { continue }
            seen.insert(bid)
            filters.append(.app(bundleID: bid, name: name))
            if filters.count >= 5 { break }
        }
        return filters
    }

    static let renderPageSize = 200

    struct Page: Sendable {
        let items: [ClipboardItem]
        let hasMore: Bool
        let totalCount: Int
        let highlights: [UUID: Set<Int>]
    }

    nonisolated static func computePage(
        snapshot: ClipboardSearchService.Snapshot,
        query: String,
        filter: FilterType,
        visibleCount: Int
    ) -> Page {
        if query.isEmpty && filter == .all {
            let page = ClipboardListPaginator.page(from: snapshot.items, visibleCount: visibleCount) { _ in true }
            return Page(
                items: page.items, hasMore: page.hasMore, totalCount: snapshot.items.count, highlights: [:]
            )
        }
        let predicate: ((ClipboardItem) -> Bool)? = filter == .all ? nil : filter.matches
        let searched = ClipboardSearchService.search(
            query, limit: visibleCount + 1, where: predicate, snapshot: snapshot
        )
        let hasMore = searched.count > visibleCount
        let page = Array(searched.prefix(visibleCount))
        var map: [UUID: Set<Int>] = [:]
        let terms = FuzzySearch.parseQuery(query).textTokens.joined(separator: " ")
        if let highlighter = FuzzySearch.Highlighter(terms) {
            for item in page {
                if Task.isCancelled { break }
                let displayText = item.type == .image ? (item.ocrText ?? "") : item.displayText
                if let indices = highlighter.matchedIndices(in: displayText) {
                    map[item.id] = indices
                }
            }
        }
        return Page(
            items: page,
            hasMore: hasMore,
            totalCount: hasMore ? page.count + 1 : page.count,
            highlights: map
        )
    }
}
