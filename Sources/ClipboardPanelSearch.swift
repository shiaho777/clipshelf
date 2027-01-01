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

    static func currentApp(bundleID: String?, name: String?) -> FilterType? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return .app(bundleID: bundleID, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? bundleID)
    }

    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2.fill"
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .app: return "app"
        }
    }

    var sourceID: String? {
        guard case .app(let bundleID, _) = self else { return nil }
        return bundleID
    }

    var isAppFilter: Bool { sourceID != nil }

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
    @Published private(set) var page: Page
    @Published private(set) var isSearching = false
    @Published private(set) var isReplacing = false
    private var pending: Task<Void, Never>?
    private var visibleCount = renderPageSize
    private var lastSearchTime: Duration = .zero

    nonisolated static func delay(for query: String, count: Int, previous: Duration) -> Duration {
        guard count <= 2_000, previous < .milliseconds(80), query.prefix(2).count == 2 else {
            return .milliseconds(150)
        }
        return .milliseconds(60)
    }

    init(initialItems: [ClipboardItem] = []) {
        page = Self.recentPage(initialItems, limit: Self.renderPageSize)
    }

    private nonisolated static func recentPage(_ items: [ClipboardItem], limit: Int) -> Page {
        let page = ClipboardListPaginator.page(from: items, visibleCount: limit) { _ in true }
        return Page(items: page.items, hasMore: page.hasMore, totalCount: items.count, highlighter: nil)
    }

    func reveal(_ id: UUID, in items: [ClipboardItem]) -> Int? {
        cancel()
        let index = items.firstIndex { $0.id == id }
        visibleCount = max(Self.renderPageSize, (index ?? 0) + 1)
        page = Self.recentPage(items, limit: visibleCount)
        return index
    }

    func dismiss() {
        cancel()
        visibleCount = Self.renderPageSize
        page = Page(items: [], hasMore: false, totalCount: 0, highlighter: nil)
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        if isSearching { isSearching = false }
        if isReplacing { isReplacing = false }
    }

    func update(
        snapshot: ClipboardSearchService.Snapshot, text: String, filter: FilterType,
        reset: Bool = false, loadMore: Bool = false, debounce: Bool = false,
        storedCount: Int? = nil, onUpdate: @escaping (Page) -> Void
    ) {
        pending?.cancel()
        pending = nil
        if reset { visibleCount = Self.renderPageSize }
        if loadMore { visibleCount += Self.renderPageSize }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = visibleCount
        if query.isEmpty && filter == .all {
            if isSearching { isSearching = false }
            if isReplacing { isReplacing = false }
            page = Self.computePage(snapshot: snapshot, query: query, filter: filter, visibleCount: count)
            onUpdate(page)
            return
        }
        let delay = Self.delay(for: query, count: max(snapshot.items.count, storedCount ?? Int.max), previous: lastSearchTime)
        let deadline = ContinuousClock.now + delay
        if !isSearching { isSearching = true }
        let replacing = reset && !page.items.isEmpty
        if isReplacing != replacing { isReplacing = replacing }
        pending = Task { [weak self] in
            if debounce { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard !Task.isCancelled else { return }
            let start = ContinuousClock.now
            let result = await ClipboardSearchService.inBackground {
                Self.computePage(snapshot: snapshot, query: query, filter: filter, visibleCount: count)
            }
            guard !Task.isCancelled, let self else { return }
            self.lastSearchTime = start.duration(to: .now)
            self.page = result
            self.pending = nil
            self.isReplacing = false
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
        let revision = UUID()
        let items: [ClipboardItem]
        let hasMore: Bool
        let totalCount: Int
        let highlighter: FuzzySearch.Highlighter?
    }

    nonisolated static func computePage(
        snapshot: ClipboardSearchService.Snapshot,
        query: String,
        filter: FilterType,
        visibleCount: Int
    ) -> Page {
        if query.isEmpty && filter == .all {
            return recentPage(snapshot.items, limit: visibleCount)
        }
        let predicate: ((ClipboardItem) -> Bool)? = filter == .all ? nil : filter.matches
        let searched = ClipboardSearchService.search(
            query, limit: visibleCount + 1, where: predicate, snapshot: snapshot.forPanel()
        )
        let hasMore = searched.count > visibleCount
        let page = Array(searched.prefix(visibleCount))
        let terms = FuzzySearch.parseQuery(query).textTokens.joined(separator: " ")
        return Page(
            items: page,
            hasMore: hasMore,
            totalCount: hasMore ? page.count + 1 : page.count,
            highlighter: FuzzySearch.Highlighter(terms)
        )
    }
}
