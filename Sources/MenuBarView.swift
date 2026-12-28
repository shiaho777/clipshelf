import SwiftUI
import AppKit

private struct DiffPair: Identifiable {
    let id = UUID()
    let itemA: ClipboardItem
    let itemB: ClipboardItem
}

final class PanelNavigation: ObservableObject {
    @Published var showsSettings = false

    func openSettings(tab: Int? = nil) {
        if let tab {
            UserDefaults.standard.set(tab, forKey: "settings.section")
        }
        showsSettings = true
    }
}

struct MenuBarView: View {
    @ObservedObject var clipboardManager: ClipboardManager
    @ObservedObject var lang = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var navigation: PanelNavigation
    @State private var searchText = ""
    @State private var focusedIndex: Int?
    @State private var filterType: FilterType = .all
    @State private var previewItem: ClipboardItem?
    @State private var showClearConfirm = false
    @State private var showStackModeClearConfirm = false
    @State private var showAddItem = false
    @State private var addedItemID: UUID?
    @State private var editingItem: ClipboardItem?
    @State private var scrollProxy: ScrollViewProxy?
    @StateObject private var search: ClipboardPanelSearch
    private var filteredItems: [ClipboardItem] { search.page.items }
    @State private var isMultiSelectMode = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var selectionOrder: [UUID] = []
    @State private var lastRevision: UInt64?
    @State private var showOnboarding = !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
    @State private var diffPair: DiffPair?
    @State private var unlockedItemIDs: Set<UUID> = []
    @State private var cachedAppFilters: [FilterType] = []
    @FocusState private var isSearchFocused: Bool
    @Namespace private var filterAnimation
    let onPaste: (ClipboardItem, Bool) -> Bool
    let onQueuePrepared: () -> Void
    @ObservedObject private var pasteQueue = PasteQueue.shared
    @EnvironmentObject private var frontmostApp: FrontmostAppInfo

    init(
        clipboardManager: ClipboardManager,
        onPaste: @escaping (ClipboardItem, Bool) -> Bool = { _, _ in false },
        onQueuePrepared: @escaping () -> Void = {},
        navigation: PanelNavigation = PanelNavigation()
    ) {
        self.navigation = navigation
        self.clipboardManager = clipboardManager
        self.onPaste = onPaste
        self.onQueuePrepared = onQueuePrepared
        _search = StateObject(wrappedValue: ClipboardPanelSearch(initialItems: clipboardManager.items))
    }

    private func updateFilteredItems(reset: Bool = false, loadMore: Bool = false, debounce: Bool = false) {
        search.update(
            snapshot: clipboardManager.searchSnapshot(), text: searchText, filter: filterType,
            reset: reset, loadMore: loadMore, debounce: debounce
        ) { page in
            clipboardManager.prefetchThumbnails(for: page.items)
            if let hovered = RowHoverTracker.shared.itemID, !page.items.contains(where: { $0.id == hovered }) {
                RowHoverTracker.shared.set(nil)
            }
            if page.items.isEmpty {
                focusedIndex = nil
            } else if !searchText.isEmpty && (reset || focusedIndex == nil) {
                focusedIndex = 0
            } else if let index = focusedIndex, index >= page.items.count {
                focusedIndex = page.items.count - 1
            }
        }
    }

    private func loadMoreItems() {
        updateFilteredItems(loadMore: true)
    }

    private func moveFocus(_ direction: Int) {
        let count = filteredItems.count
        guard count > 0 else { return }
        RowHoverTracker.shared.set(nil)
        let newIndex: Int
        if let current = focusedIndex {
            newIndex = max(0, min(count - 1, current + direction))
        } else {
            newIndex = direction > 0 ? 0 : count - 1
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.1)) {
            focusedIndex = newIndex
        }
        if newIndex < filteredItems.count {
            scrollProxy?.scrollTo(filteredItems[newIndex].id, anchor: .center)
        }
    }
    
    private func confirmFocused(asPlainText: Bool = false) {
        guard let idx = focusedIndex, idx >= 0, idx < filteredItems.count else { return }
        pasteItem(filteredItems[idx], asPlainText: asPlainText)
    }

    private func pasteItem(_ item: ClipboardItem, asPlainText: Bool = false) {
        withItemUnlocked(item) {
            _ = onPaste(item, asPlainText)
        }
    }

    private func withItemUnlocked(_ item: ClipboardItem, action: @escaping () -> Void) {
        guard item.isSensitive && !unlockedItemIDs.contains(item.id) else {
            action()
            return
        }
        Task { @MainActor in
            do {
                try await BiometricAuthService.shared.authenticateForSession(
                    reason: LanguageManager.shared.l("biometric.unlockSensitive")
                )
                unlockedItemIDs.insert(item.id)
                action()
            } catch {
                UserNotifier.shared.show(LanguageManager.shared.l("biometric.failed"), kind: .warning)
            }
        }
    }

    private func withSelectionUnlocked(_ selected: [ClipboardItem], action: @escaping () -> Void) {
        let locked = selected.filter { $0.isSensitive && !unlockedItemIDs.contains($0.id) }
        guard !locked.isEmpty else {
            action()
            return
        }
        Task { @MainActor in
            do {
                try await BiometricAuthService.shared.authenticateForSession(
                    reason: LanguageManager.shared.l("biometric.unlockSensitive")
                )
                for item in locked { unlockedItemIDs.insert(item.id) }
                action()
            } catch {
                UserNotifier.shared.show(LanguageManager.shared.l("biometric.failed"), kind: .warning)
            }
        }
    }
    
    private func cycleFilter() {
        let all = FilterType.staticCases
        guard let i = all.firstIndex(of: filterType) else {
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) { filterType = .all }
            focusedIndex = nil
            return
        }
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) {
            filterType = all[(i + 1) % all.count]
        }
        focusedIndex = nil
    }

    private func toggleMultiSelect() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) {
            isMultiSelectMode.toggle()
            if !isMultiSelectMode {
                selectedItemIDs.removeAll()
                selectionOrder.removeAll()
            }
        }
    }

    private func mergeAndPasteSelected() {
        let selectedItems = filteredItems.filter { selectedItemIDs.contains($0.id) }
        guard !selectedItems.isEmpty else { return }
        withSelectionUnlocked(selectedItems) { [self] in
            let merged = selectedItems.map { item -> String in
                if item.type == .image { return item.recognizedText ?? "[Image]" }
                return item.content
            }.joined(separator: "\n")
            let sensitive = selectedItems.contains(where: \.isSensitive)
            let mergedItem = clipboardManager.addTextItem(
                content: merged, isSensitive: sensitive, expiresAt: selectedItems.compactMap(\.expiresAt).min()
            )
            guard onPaste(mergedItem, false) else { return }
            isMultiSelectMode = false
            selectedItemIDs.removeAll()
        }
    }

    private func queueSelectedForPaste() {
        let selectedItems = filteredItems.filter { selectedItemIDs.contains($0.id) }
        guard !selectedItems.isEmpty else { return }
        withSelectionUnlocked(selectedItems) { [self] in
            PasteQueue.shared.enqueue(selectedItems)
            isMultiSelectMode = false
            selectedItemIDs.removeAll()
            onQueuePrepared()
        }
    }

    private func handleTransform(_ result: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(result, forType: .string)
        clipboardManager.acknowledgePasteboardWrite()
        clipboardManager.addTextItem(content: result)
    }

    @ViewBuilder
    private func historyRow(index: Int, item: ClipboardItem) -> some View {
        let isImageRow = item.type == .image
        let isFileURLRow = item.type == .fileURL
        let imageURL = isImageRow ? clipboardManager.imageFileURL(for: item) : nil
        let rowFilePaths = isFileURLRow ? item.filePaths : []
        let isFocused = focusedIndex == index
        let isUnlocked = unlockedItemIDs.contains(item.id)
        let isSelected = selectedItemIDs.contains(item.id)
        let selectAction: (() -> Void)? = isMultiSelectMode ? {
            withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.7)) {
                if selectedItemIDs.contains(item.id) {
                    selectedItemIDs.remove(item.id)
                    selectionOrder.removeAll { $0 == item.id }
                } else {
                    selectedItemIDs.insert(item.id)
                    selectionOrder.append(item.id)
                }
            }
        } : nil

        ClipboardItemRow(
            item: item,
            imageURL: imageURL,
            isFocused: isFocused,
            onCopy: { asPlainText in
                pasteItem(item, asPlainText: asPlainText)
            },
            onPin: {
                withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.72)) {
                    clipboardManager.togglePin(item)
                }
            },
            onDelete: {
                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) {
                    clipboardManager.deleteItem(item)
                }
            },
            onPreview: { previewItem = item },
            onEdit: { if item.type != .image { editingItem = item } },
            onTransform: { handleTransform($0) },
            isSelected: isSelected,
            onSelect: selectAction,
            highlighter: search.page.highlighter,
            isUnlocked: isUnlocked,
            onUnlock: { unlockedItemIDs.insert(item.id) },
            onReorder: { sourceID, placeBefore in
                ClipboardDragSession.end()
                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
                    if placeBefore {
                        clipboardManager.moveItem(id: sourceID, before: item.id)
                    } else {
                        clipboardManager.moveItem(id: sourceID, after: item.id)
                    }
                }
            },
            filePaths: rowFilePaths
        )
    }

    @ViewBuilder
    private func historyList() -> some View {
        LazyVStack(spacing: 2) {
            ForEach(IndexedClipboardItems(items: filteredItems), id: \.element.id) { index, item in
                HistoryRowSlot {
                    historyRow(index: index, item: item)
                }
            }
            if search.page.hasMore {
                Button(action: loadMoreItems) {
                    Text(lang.l("list.loadMorePage"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .onAppear { loadMoreItems() }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
    }

    private func selectFilter(_ type: FilterType) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.17)) {
            filterType = type
        }
    }

    private var sourceMenu: some View {
        let current = FilterType.currentApp(bundleID: frontmostApp.bundleID, name: frontmostApp.appName)
        let active = filterType.isAppFilter
        return Menu {
            Button(lang.l("filter.all")) { selectFilter(.all) }
            if let current {
                Divider()
                sourceChoice(current, title: lang.l("filter.currentApp") + " · " + current.key)
            }
            let recent = cachedAppFilters.filter { $0.sourceID != current?.sourceID }
            if !recent.isEmpty {
                Divider()
                ForEach(recent, id: \.self) { type in
                    sourceChoice(type, title: type.key)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                Text(active ? filterType.key : lang.l("filter.source"))
                    .lineLimit(1)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(active ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 7)
            .frame(height: 29)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(maxWidth: 103, minHeight: 29)
        .background(Color.accentColor.opacity(active ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
        .help(active ? filterType.key : lang.l("filter.source"))
    }

    private func sourceChoice(_ type: FilterType, title: String) -> some View {
        Button { selectFilter(type.sourceID == filterType.sourceID ? .all : type) } label: {
            if filterType.sourceID == type.sourceID {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var resultCount: String {
        if filterType == .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return lang.l("items.count", clipboardManager.items.count)
        }
        return lang.l(search.page.hasMore ? "search.results.more" : "search.results", search.page.totalCount)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Spacer()
            LanguageSwitcherButton()
            SheetHeaderIconButton(icon: "gearshape", help: lang.l("settings.title")) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    navigation.showsSettings = true
                }
            }
            .contextMenu {
                Button {
                    navigation.openSettings(tab: 1)
                } label: {
                    Label(lang.l("queue.testRules"), systemImage: "wand.and.rays")
                }
                Divider()
                Button(role: .destructive) { showClearConfirm = true } label: {
                    Label(lang.l("button.clear"), systemImage: "trash")
                }
                Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
                    Label(lang.l("button.quit"), systemImage: "power")
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .overlay {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                Text(lang.l("app.title"))
            }
            .font(.system(size: 13, weight: .semibold, design: .rounded))
        }
    }

    var body: some View {
        Group {
            if !lang.hasSelectedLanguage {
                LanguagePickerView()
            } else {
                mainContent
            }
        }
        .background(DesignSystem.panel)
        .ignoresSafeArea(.container, edges: .top)
    }

    private var mainContent: some View {
        ZStack {
            if navigation.showsSettings {
                SettingsEmbeddedView(
                    clipboardManager: clipboardManager,
                    onBack: {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                            navigation.showsSettings = false
                        }
                    }
                )
            } else {
                historyContent
            }
        }
    }

    private var historyContent: some View {
        VStack(spacing: 0) {
            toolbar
            SearchField(text: $searchText, reduceMotion: reduceMotion, focus: $isSearchFocused)
            HStack(spacing: 3) {
                ForEach(FilterType.staticCases, id: \.self) { type in
                    ShelfTab(title: lang.l(type.key), icon: type.symbol, selected: filterType == type, namespace: filterAnimation) {
                        selectFilter(type)
                    }
                }
                if !cachedAppFilters.isEmpty || frontmostApp.bundleID != nil || filterType.isAppFilter {
                    Divider().frame(height: 15).padding(.horizontal, 2)
                    sourceMenu
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider().opacity(0.6)
            AccessibilityPermissionBanner()
            NoticeBanner()

            if pasteQueue.isActive || pasteQueue.stackMode {
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: pasteQueue.stackMode ? "square.stack.3d.up.fill" : "doc.on.clipboard.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.accentColor)
                        Text(lang.l("queue.title"))
                            .font(.system(size: 11, weight: .semibold))
                        if pasteQueue.stackMode {
                            TagBadge(lang.l("queue.stackMode"), color: .accentColor, fontSize: 9)
                        }
                        if pasteQueue.remaining > 0 {
                            Text(lang.l("queue.remaining", pasteQueue.remaining))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            if pasteQueue.stackMode && pasteQueue.remaining > 0 {
                                showStackModeClearConfirm = true
                            } else {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                    pasteQueue.stackMode.toggle()
                                }
                            }
                        } label: {
                            Image(systemName: pasteQueue.stackMode ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(pasteQueue.stackMode ? .accentColor : .secondary.opacity(0.65))
                        }
                        .buttonStyle(.plain)
                        .help(lang.l("queue.stackMode.help"))
                        if pasteQueue.remaining > 0 {
                            Button(lang.l("queue.clear")) { pasteQueue.clear() }
                                .font(.system(size: 10))
                                .foregroundColor(.red.opacity(0.7))
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)

                    ForEach(Array(pasteQueue.pendingItemsPrefix(3).enumerated()), id: \.offset) { idx, item in
                        HStack(spacing: 6) {
                            ShelfKey(text: "\(idx + 1)")
                            Text(item.isSensitive ? lang.l("item.sensitive.title") : item.type == .image ? lang.l("item.image") : item.displayText)
                                .lineLimit(1)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                    pasteQueue.remove(at: idx)
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 19)
                            }
                            .buttonStyle(ShelfButtonStyle())
                            .accessibilityLabel(lang.l("action.delete"))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 3)
                    }
                    if pasteQueue.remaining > 3 {
                        Text(lang.l("list.loadMore", pasteQueue.remaining - 3))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 4)
                    }
                }
                .background(Color.accentColor.opacity(0.07))
                .overlay(alignment: .bottom) { Divider().opacity(0.3) }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    if filteredItems.isEmpty && search.isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.vertical, 60)
                    } else if filteredItems.isEmpty && showOnboarding && searchText.isEmpty && filterType == .all {
                        OnboardingView {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.78)) {
                                showOnboarding = false
                            }
                            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    } else if filteredItems.isEmpty {
                        EmptyStateView(
                            icon: searchText.isEmpty ? "clipboard" : "magnifyingglass",
                            message: searchText.isEmpty ? lang.l("empty.message") : lang.l("search.noResults"),
                            actionTitle: searchText.isEmpty ? nil : lang.l("search.clearSearch"),
                            action: searchText.isEmpty ? nil : {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7)) {
                                    searchText = ""
                                }
                            }
                        )
                        .padding(.vertical, 60)
                    } else {
                        historyList()
                    }
                }
                .onAppear { scrollProxy = proxy }
                .onDisappear { scrollProxy = nil }
            }
            .frame(minHeight: 0, maxHeight: .infinity)
            .background(Color(NSColor.textBackgroundColor).opacity(0.52))
            .background(KeyboardShortcutHandler(
                onArrowPressed: { moveFocus($0) },
                onEnterPressed: { confirmFocused(asPlainText: $0) },
                onEscPressed: {
                    if isMultiSelectMode {
                        toggleMultiSelect()
                    } else if !searchText.isEmpty {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7)) { searchText = "" }
                    } else {
                        NSApp.keyWindow?.close()
                    }
                },
                onTabPressed: { cycleFilter() },
                onSpacePressed: {
                    if let idx = focusedIndex, idx < filteredItems.count {
                        let item = filteredItems[idx]
                        withItemUnlocked(item) { previewItem = item }
                    } else if let hovered = RowHoverTracker.shared.itemID,
                              let item = filteredItems.first(where: { $0.id == hovered }) {
                        withItemUnlocked(item) { previewItem = item }
                    }
                },
                onEditPressed: {
                    if let idx = focusedIndex, idx < filteredItems.count {
                        let item = filteredItems[idx]
                        guard item.type != .image else { return }
                        withItemUnlocked(item) { editingItem = item }
                    }
                }
            ))
            
            Divider().opacity(0.6)

            HStack(spacing: 6) {
                if isMultiSelectMode {
                    Text(lang.l("multiselect.count", selectedItemIDs.count))
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                    HStack(spacing: 6) {
                        if selectedItemIDs.count == 2 {
                            BottomBarButton(icon: "arrow.left.arrow.right", label: lang.l("multiselect.compare")) {
                                let ordered = selectionOrder.compactMap { id in
                                    filteredItems.first { $0.id == id }
                                }
                                guard ordered.count == 2 else {
                                    let selected = filteredItems.filter { selectedItemIDs.contains($0.id) }
                                    guard selected.count == 2 else { return }
                                    diffPair = DiffPair(itemA: selected[0], itemB: selected[1])
                                    return
                                }
                                diffPair = DiffPair(itemA: ordered[0], itemB: ordered[1])
                            }
                            .font(.system(size: 11, weight: .medium))
                        }
                        BottomBarButton(icon: "arrow.triangle.merge", label: lang.l("multiselect.merge")) { mergeAndPasteSelected() }
                            .font(.system(size: 11, weight: .medium))
                            .disabled(selectedItemIDs.isEmpty)
                        BottomBarButton(icon: "text.badge.plus", label: lang.l("multiselect.queue")) { queueSelectedForPaste() }
                            .font(.system(size: 11, weight: .medium))
                            .disabled(selectedItemIDs.isEmpty)
                        BottomBarButton(icon: "xmark", label: lang.l("button.cancel")) { toggleMultiSelect() }
                            .font(.system(size: 11, weight: .medium))
                    }
                } else {
                    Text(resultCount)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .layoutPriority(1)
                    ShelfKey(text: HotKeyManager.shared.mainHotKey.displayString)
                        .fixedSize()
                        .help(lang.l("hotkey.main"))
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        BottomBarButton(icon: pasteQueue.stackMode ? "square.stack.3d.up.fill" : "square.stack.3d.up", tint: pasteQueue.stackMode ? .accentColor : .secondary, label: lang.l("queue.stackMode")) {
                            if pasteQueue.stackMode && pasteQueue.remaining > 0 {
                                showStackModeClearConfirm = true
                            } else {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                    pasteQueue.stackMode.toggle()
                                }
                            }
                        }
                        .help(lang.l("queue.stackMode.help"))
                        BottomBarButton(icon: "plus.circle", label: lang.l("history.add")) { showAddItem = true }
                            .keyboardShortcut("n", modifiers: .command)
                        BottomBarButton(icon: "checklist", label: lang.l("multiselect.title")) { toggleMultiSelect() }
                    }
                }
            }
            .padding(.horizontal, 14)
            .lineLimit(1)
            .padding(.vertical, 7)
        }
        .frame(minWidth: 300, maxWidth: .infinity)
        .onAppear {
            searchText = ""
            focusedIndex = nil
            filterType = .all
            if !BiometricAuthService.shared.isSessionUnlocked {
                unlockedItemIDs = []
            }
            cachedAppFilters = ClipboardPanelSearch.appFilters(from: clipboardManager.items)
            if lastRevision != nil || search.page.totalCount != clipboardManager.items.count {
                updateFilteredItems(reset: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isSearchFocused = true
            }
        }
        .onDisappear {
            search.dismiss()
            clipboardManager.cancelThumbnailPrefetch()
        }
        .onChange(of: searchText) { _ in
            guard addedItemID == nil || !searchText.isEmpty else { return }
            focusedIndex = nil
            updateFilteredItems(reset: true, debounce: true)
        }
        .onChange(of: filterType) { _ in
            guard addedItemID == nil || filterType != .all else { return }
            focusedIndex = nil
            updateFilteredItems(reset: true)
        }
        .task(id: clipboardManager.historyRevision) {
            let revision = clipboardManager.historyRevision
            let previous = lastRevision
            lastRevision = revision
            guard let previous, previous != revision else { return }
            search.cancel()
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            cachedAppFilters = ClipboardPanelSearch.appFilters(from: clipboardManager.items)
            updateFilteredItems()
        }
        .popupWindow(item: $previewItem, size: WindowLayout.previewSize) { item in
            PreviewSheet(
                item: item,
                image: clipboardManager.resolvedImage(for: item),
                imageURL: clipboardManager.imageFileURL(for: item)
            ) { itemToPaste in
                pasteItem(itemToPaste)
            }
        }
        .popupWindow(item: $editingItem, size: WindowLayout.editorSize) { item in
            EditSheet(item: item, clipboardManager: clipboardManager) { edited in
                onPaste(edited, false)
            }
        }
        .popupWindow(isPresented: $showAddItem, size: WindowLayout.editorSize) {
            AddHistoryItemSheet(clipboardManager: clipboardManager) { item in
                searchText = ""
                filterType = .all
                addedItemID = item.id
                showAddItem = false
            }
        }
        .task(id: addedItemID) {
            guard let id = addedItemID else { return }
            defer { if addedItemID == id { addedItemID = nil } }
            let index = search.reveal(id, in: clipboardManager.items)
            focusedIndex = index
            await Task.yield()
            guard !Task.isCancelled, let index, filteredItems.indices.contains(index), filteredItems[index].id == id else { return }
            scrollProxy?.scrollTo(id, anchor: .top)
        }
        .alert(lang.l("settings.clearAllConfirm"), isPresented: $showClearConfirm) {
            Button(lang.l("button.cancel"), role: .cancel) {}
            Button(lang.l("button.clear"), role: .destructive) {
                withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75)) { clipboardManager.clearAll() }
            }
        }
        .alert(lang.l("queue.stackModeClearConfirm"), isPresented: $showStackModeClearConfirm) {
            Button(lang.l("button.cancel"), role: .cancel) {}
            Button(lang.l("queue.clearAndExit"), role: .destructive) {
                pasteQueue.clear()
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    pasteQueue.stackMode = false
                }
            }
        }
        .popupWindow(item: $diffPair) { pair in
            DiffViewerSheet(itemA: pair.itemA, itemB: pair.itemB)
        }
    }
}

private struct HistoryRowSlot<Content: View>: View {
    @ViewBuilder var content: () -> Content
    private final class Measurement {
        var height: CGFloat = 0
    }

    @State private var measurement = Measurement()
    @State private var offscreen = false

    var body: some View {
        ZStack {
            if offscreen && measurement.height > 0 {
                Color.clear.frame(height: measurement.height)
            } else {
                content()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measurement.height = $0 }
            }
        }
        .onAppear { offscreen = false }
        .onDisappear { offscreen = true }
    }
}
