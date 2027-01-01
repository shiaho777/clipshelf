import SwiftUI
import Combine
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
    @State private var focus = PanelRowFocus()
    @State private var thumbnailWindow = ThumbnailWindow()
    @State private var filterType: FilterType = .all
    @State private var previewItem: ClipboardItem?
    @State private var showClearConfirm = false
    @State private var showAddItem = false
    @State private var draft = AddHistoryDraft()
    @State private var toolbarInset: CGFloat = 60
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
    @Namespace private var filterAnimation
    @AppStorage(ShelfTheme.key) private var theme = ShelfTheme.ocean
    @State private var compact = false
    @State private var expanded = ProcessInfo.processInfo.arguments.contains("-ClipShelfRenderPreview")
    @State private var committedID: UUID?
    @State private var interactionRevision = 0
    private let fitResults: (Int?) -> Void
    let onAction: (ClipboardItem, PanelAction) -> Bool
    @EnvironmentObject private var frontmostApp: FrontmostAppInfo

    init(
        clipboardManager: ClipboardManager,
        initialWidth: CGFloat = WindowLayout.mainPanelSize.width,
        onAction: @escaping (ClipboardItem, PanelAction) -> Bool = { _, _ in false },
        navigation: PanelNavigation = PanelNavigation(),
        fitResults: @escaping (Int?) -> Void = { _ in }
    ) {
        _compact = State(initialValue: initialWidth < 396)
        _cachedAppFilters = State(initialValue: ClipboardPanelSearch.appFilters(from: clipboardManager.items))
        self.navigation = navigation
        self.fitResults = fitResults
        self.clipboardManager = clipboardManager
        self.onAction = onAction
        _search = StateObject(wrappedValue: ClipboardPanelSearch(initialItems: clipboardManager.items))
    }

    private func updateFilteredItems(reset: Bool = false, loadMore: Bool = false, debounce: Bool = false) {
        search.update(
            snapshot: clipboardManager.searchSnapshot(), text: searchText, filter: filterType,
            reset: reset, loadMore: loadMore, debounce: debounce, storedCount: clipboardManager.totalStoredCount
        ) { page in
            if reset {
                interactionRevision += 1
                focus.keyboard = false
                focus.hovered = RowHoverTracker.shared.itemID
                if let first = page.items.first { scrollProxy?.scrollTo(first.id, anchor: .top) }
            }
            fitResults(filterType == .all && searchText.isEmpty ? nil : page.items.count)
            clipboardManager.prefetchThumbnails(for: page.items)
            if let hovered = focus.hovered ?? RowHoverTracker.shared.itemID, !page.items.contains(where: { $0.id == hovered }) {
                RowHoverTracker.shared.set(nil)
                focus.hovered = nil
            }
            if page.items.isEmpty {
                focus.index = nil
            } else if !searchText.isEmpty && (reset || focus.index == nil) {
                focus.index = 0
            } else if let index = focus.index, index >= page.items.count {
                focus.index = page.items.count - 1
            }
        }
    }

    private func loadMoreItems() {
        guard !search.isReplacing else { return }
        updateFilteredItems(loadMore: true)
    }

    private func moveFocus(_ direction: Int) {
        let count = filteredItems.count
        guard count > 0, !search.isReplacing else { return }
        RowHoverTracker.shared.set(nil)
        focus.hovered = nil
        focus.keyboard = true
        let newIndex: Int
        if let current = focus.index {
            newIndex = max(0, min(count - 1, current + direction))
        } else {
            newIndex = direction > 0 ? 0 : count - 1
        }
        focus.index = newIndex
        let id = filteredItems[newIndex].id
        if (NSApp.keyWindow as? FloatingPanel)?.scrollToRow(id, anchor: 0.32) != true {
            scrollProxy?.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.32))
        }
    }
    
    private var actionIndex: Int? {
        guard let index = focus.index, filteredItems.indices.contains(index) else { return nil }
        return index
    }

    private func confirmFocused(asPlainText: Bool = false) {
        guard !search.isReplacing, let idx = actionIndex else { return }
        perform(.selection(plainText: asPlainText), on: filteredItems[idx])
    }

    private func perform(_ action: PanelAction, on item: ClipboardItem) {
        withItemUnlocked(item) {
            if onAction(item, action) { committedID = item.id }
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
            withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) { filterType = .all }
            focus.index = nil
            return
        }
        withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
            filterType = all[(i + 1) % all.count]
        }
        focus.index = nil
    }

    private func toggleMultiSelect() {
        withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
            isMultiSelectMode.toggle()
            if !isMultiSelectMode {
                selectedItemIDs.removeAll()
                selectionOrder.removeAll()
            }
        }
    }

    private func compareSelected() {
        guard !search.isReplacing, selectedItemIDs.count == 2 else { return }
        let ordered = selectionOrder.compactMap { id in filteredItems.first { $0.id == id } }
        guard ordered.count == 2 else { return }
        withSelectionUnlocked(ordered) {
            diffPair = DiffPair(itemA: ordered[0], itemB: ordered[1])
        }
    }

    private func mergeAndCopySelected() {
        guard !search.isReplacing else { return }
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
            guard onAction(mergedItem, .copy) else { return }
            isMultiSelectMode = false
            selectedItemIDs.removeAll()
            selectionOrder.removeAll()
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
    private func historyRow(_ item: ClipboardItem, state: HistoryRowState, highlight: PanelRowFocus.Highlight) -> some View {
        let isImageRow = item.type == .image
        let isFileURLRow = item.type == .fileURL
        let imageURL = isImageRow ? clipboardManager.imageFileURL(for: item) : nil
        let rowFilePaths = isFileURLRow ? item.filePaths : []
        let selectAction: (() -> Void)? = state.multiple ? {
            withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                if selectedItemIDs.contains(item.id) {
                    selectedItemIDs.remove(item.id)
                    selectionOrder.removeAll { $0 == item.id }
                } else {
                    selectedItemIDs.insert(item.id)
                    selectionOrder.append(item.id)
                }
            }
        } : nil

        let thumbnail = imageURL.flatMap { ImageCache.shared.cachedPanelThumbnail(for: $0.lastPathComponent) }
        ClipboardItemRow(
            item: item,
            image: thumbnail,
            imageURL: imageURL,
            imageText: ImageRowText(item: item, unlocked: state.unlocked),
            isFocused: highlight != .none,
            keyboardFocus: highlight == .keyboard,
            compact: state.compact,
            committed: state.committed,
            onAction: { perform($0, on: item) },
            onPin: {
                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                    clipboardManager.togglePin(item)
                }
            },
            onDelete: {
                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                    clipboardManager.deleteItem(item)
                }
            },
            onPreview: { previewItem = item },
            onEdit: { if item.type != .image { editingItem = item } },
            onTransform: { handleTransform($0) },
            isSelected: state.selected,
            onSelect: selectAction,
            onHoverChange: { inside in
                guard !focus.keyboard, focus.index != nil else { return }
                focus.hovered = inside ? item.id : nil
            },
            highlighter: search.page.highlighter,
            isUnlocked: state.unlocked,
            onUnlock: { unlockedItemIDs.insert(item.id) },
            onReorder: { sourceID, placeBefore in
                ClipboardDragSession.end()
                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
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
        LazyVStack(spacing: 8) {
            ForEach(IndexedClipboardItems(items: filteredItems), id: \.element.id) { index, item in
                let state = HistoryRowState(
                    revision: search.page.revision, id: item.id, compact: compact,
                    index: index, committed: committedID == item.id,
                    multiple: isMultiSelectMode, selected: selectedItemIDs.contains(item.id),
                    unlocked: unlockedItemIDs.contains(item.id), reduced: reduceMotion
                )
                HistoryRowSlot(state: state, focus: focus, onVisible: {
                    guard state.revision == search.page.revision else { return }
                    let items = search.page.items
                    if let next = thumbnailWindow.next(after: index, count: items.count, revision: state.revision),
                       items[next].type == .image {
                        clipboardManager.prefetchNextThumbnail(for: items[next])
                    }
                }) { highlight in
                    historyRow(item, state: state, highlight: highlight)
                }
                .equatable()
                .modifier(MochiRowEntrance(index: index, expanded: expanded, reduced: reduceMotion))
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity.combined(with: .offset(y: 25)).combined(with: .scale(scale: 0.91)),
                    removal: .opacity.combined(with: .offset(y: -22)).combined(with: .scale(scale: 0.94))
                ))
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
        .padding(.horizontal, compact ? 12 : 19)
        .animation(reduceMotion ? nil : MochiSpring.standard.animation, value: interactionRevision)
        .allowsHitTesting(!search.isReplacing)
        .accessibilityHidden(search.isReplacing)
    }

    private func selectFilter(_ type: FilterType) {
        withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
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
            HStack(spacing: 3) {
                if active { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) }
                Text(active ? filterType.key : lang.l("filter.source"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 5)
            .frame(width: active ? (compact ? 76 : 106) : (compact ? 62 : lang.language == "zh" ? 56 : 78), height: compact ? 31 : 34)
            .font(.system(size: compact ? 12 : 14, weight: .medium))
            .foregroundStyle(active ? theme.onPrimary : DesignSystem.ink)
            .background(active ? theme.primary : DesignSystem.field, in: MochiRectangle(radius: 18))
        }
        .menuStyle(.button)
        .buttonStyle(ShelfButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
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

    private var utilities: some View {
        HStack(spacing: 1) {
            LanguageSwitcherButton()
            SheetHeaderIconButton(icon: "gearshape", help: lang.l("settings.title")) {
                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                    navigation.showsSettings = true
                }
            }
            .contextMenu {
                Button {
                    navigation.openSettings(tab: 1)
                } label: {
                    Label(lang.l("rules.test.title"), systemImage: "wand.and.rays")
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
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            Text(lang.l("app.title"))
                .font(.system(size: 24, weight: .bold))
                .tracking(-0.85)
                .foregroundStyle(DesignSystem.ink)
            Spacer()
            Button {
                if !draft.isSaving { showAddItem.toggle() }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(DesignSystem.ink)
                    .background(theme.container.opacity(0.76), in: Circle())
                    .rotationEffect(.degrees(showAddItem ? 45 : 0))
                    .animation(reduceMotion ? nil : (showAddItem ? MochiSpring.pop : .settle).animation, value: showAddItem)
            }
            .buttonStyle(ShelfButtonStyle())
            .keyboardShortcut("n", modifiers: .command)
            .help(lang.l(showAddItem ? "history.add.collapse" : "history.add"))
            .accessibilityLabel(lang.l(showAddItem ? "history.add.collapse" : "history.add"))
        }
        .padding(.horizontal, compact ? 16 : 23)
        .frame(height: compact ? 54 : 65)
        .background {
            if theme == .coast { CoastHeader(active: !searchText.isEmpty) }
        }
    }

    private var filters: some View {
        HStack(spacing: compact ? 4 : 8) {
            ForEach(FilterType.staticCases, id: \.self) { type in
                ShelfTab(title: lang.l(type.key), icon: type.symbol, selected: filterType == type,
                         namespace: filterAnimation, compact: compact, filter: true) {
                    selectFilter(type)
                }
            }
            if !cachedAppFilters.isEmpty || frontmostApp.bundleID != nil || filterType.isAppFilter {
                sourceMenu
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, compact ? 12 : 19)
        .frame(height: compact ? 52 : 66)
    }

    var body: some View {
        Group {
            if !lang.hasSelectedLanguage {
                LanguagePickerView()
            } else {
                mainContent
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 396 } action: { compact = $0 }
        .modifier(ShelfSurface(radius: ShelfMotion.cornerRadius(compact: compact)))
        .onChange(of: navigation.showsSettings) { show in
            if show { fitResults(nil) }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var mainContent: some View {
        ZStack {
            if navigation.showsSettings {
                SettingsEmbeddedView(
                    clipboardManager: clipboardManager,
                    onBack: {
                        withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                            navigation.showsSettings = false
                        }
                    }
                )
            } else {
                historyContent
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: -44)))
            }
        }
    }

    private var bottomToolbar: some View {
        VStack(spacing: 0) {
            AutoPasteControl(inSettings: false)
                .modifier(MochiFloatingToolbar(interactive: false))
                .padding(.horizontal, compact ? 10 : 16)
            HStack(spacing: 5) {
                if isMultiSelectMode {
                    Text(lang.l("multiselect.count", selectedItemIDs.count))
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(DesignSystem.ink)
                        .monospacedDigit()
                    Spacer()
                    HStack(spacing: 6) {
                        if selectedItemIDs.count == 2 {
                            BottomBarButton(icon: "arrow.left.arrow.right", label: lang.l("multiselect.compare")) { compareSelected() }
                                .font(.system(size: 11, weight: .medium))
                                .disabled(search.isReplacing)
                        }
                        BottomBarButton(icon: "arrow.triangle.merge", label: lang.l("multiselect.merge")) { mergeAndCopySelected() }
                            .font(.system(size: 11, weight: .medium))
                            .disabled(search.isReplacing || selectedItemIDs.isEmpty)
                        BottomBarButton(icon: "xmark", label: lang.l("button.cancel")) { toggleMultiSelect() }
                            .font(.system(size: 11, weight: .medium))
                    }
                } else {
                    Text(resultCount)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(DesignSystem.ink)
                        .monospacedDigit()
                        .layoutPriority(1)
                    ShelfKey(text: HotKeyManager.shared.mainHotKey.displayString)
                        .fixedSize()
                        .help(lang.l("hotkey.main"))
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        BottomBarButton(icon: "checklist", label: lang.l("multiselect.title")) { toggleMultiSelect() }
                        utilities
                        SheetHeaderIconButton(icon: "xmark", help: lang.l("panel.close")) {
                            if let panel = NSApp.keyWindow as? FloatingPanel { panel.requestClose() }
                        }
                    }
                }
            }
            .padding(.leading, compact ? 11 : 16)
            .padding(.trailing, compact ? 6 : 9)
            .lineLimit(1)
            .frame(height: 44)
            .modifier(MochiFloatingToolbar())
            .padding(.horizontal, compact ? 10 : 16)
        }
        .padding(.vertical, 8)
    }

    private var historyContent: some View {
        VStack(spacing: 0) {
            toolbar
            PanelSearchField(text: $searchText, reduceMotion: reduceMotion, theme: theme)
                .frame(height: SearchField.Size.regular.height)
                .padding(.horizontal, compact ? 12 : 19)
            filters
            NoticeBanner()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if filteredItems.isEmpty && search.isSearching {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.vertical, 60)
                        } else if filteredItems.isEmpty && showOnboarding && searchText.isEmpty && filterType == .all {
                            OnboardingView {
                                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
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
                                    withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                                        searchText = ""
                                    }
                                }
                            )
                            .padding(.vertical, 60)
                        } else {
                            historyList()
                        }
                    }
                    .padding(.bottom, toolbarInset)
                }
                .onAppear { scrollProxy = proxy }
                .onDisappear { scrollProxy = nil }
            }
            .frame(minHeight: 0, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if search.isReplacing { ProgressView().controlSize(.small).padding(.trailing, 23).padding(.top, 6) }
            }
            .background(KeyboardShortcutHandler(
                onArrowPressed: { moveFocus($0) },
                onEnterPressed: { confirmFocused(asPlainText: $0) },
                onEscPressed: {
                    if showAddItem {
                        if !draft.isSaving { showAddItem = false }
                    } else if isMultiSelectMode {
                        toggleMultiSelect()
                    } else if !searchText.isEmpty {
                        withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) { searchText = "" }
                    } else if let panel = NSApp.keyWindow as? FloatingPanel {
                        panel.requestClose()
                    }
                },
                onTabPressed: { cycleFilter() },
                onSpacePressed: {
                    guard !search.isReplacing else { return }
                    if let idx = actionIndex {
                        let item = filteredItems[idx]
                        withItemUnlocked(item) { previewItem = item }
                    } else if let hovered = RowHoverTracker.shared.itemID,
                              let item = filteredItems.first(where: { $0.id == hovered }) {
                        withItemUnlocked(item) { previewItem = item }
                    }
                },
                onEditPressed: {
                    guard !search.isReplacing else { return }
                    if let idx = actionIndex {
                        let item = filteredItems[idx]
                        guard item.type != .image else { return }
                        withItemUnlocked(item) { editingItem = item }
                    }
                }
            ))
            .overlay(alignment: .bottom) {
                bottomToolbar
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarInset = $0 }
            }
        }
        .frame(minWidth: 300, maxWidth: .infinity)
        .onAppear {
            focus.hovered = nil
            committedID = nil
            expanded = true
            searchText = ""
            focus.index = nil
            filterType = .all
            if !BiometricAuthService.shared.isSessionUnlocked {
                unlockedItemIDs = []
            }
            if lastRevision != nil || search.page.totalCount != clipboardManager.items.count {
                cachedAppFilters = ClipboardPanelSearch.appFilters(from: clipboardManager.items)
                updateFilteredItems(reset: true)
            }
        }
        .onDisappear {
            focus.keyboard = false
            expanded = false
            search.dismiss()
            clipboardManager.cancelThumbnailPrefetch()
        }
        .onChange(of: searchText) { _ in
            guard addedItemID == nil || !searchText.isEmpty else { return }
            focus.index = nil
            updateFilteredItems(reset: true, debounce: true)
        }
        .onChange(of: filterType) { _ in
            guard addedItemID == nil || filterType != .all else { return }
            focus.index = nil
            updateFilteredItems(reset: true)
        }
        .task(id: clipboardManager.historyRevision) {
            let revision = clipboardManager.historyRevision
            let previous = lastRevision
            lastRevision = revision
            guard let previous, previous != revision else { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            cachedAppFilters = ClipboardPanelSearch.appFilters(from: clipboardManager.items)
            updateFilteredItems(reset: search.isReplacing)
        }
        .popupWindow(item: $previewItem, size: WindowLayout.previewSize) { item in
            PreviewSheet(
                item: item,
                image: clipboardManager.resolvedImage(for: item),
                imageURL: clipboardManager.imageFileURL(for: item)
            ) { itemToCopy in
                onAction(itemToCopy, .copy)
            }
        }
        .popupWindow(item: $editingItem, size: WindowLayout.editorSize) { item in
            EditSheet(item: item, clipboardManager: clipboardManager) { edited in
                onAction(edited, .copy)
            }
        }
        .popupWindow(isPresented: $showAddItem, size: WindowLayout.editorSize) {
            AddHistoryItemSheet(clipboardManager: clipboardManager, draft: draft) { item in
                searchText = ""
                filterType = .all
                addedItemID = item.id
                draft = AddHistoryDraft()
                showAddItem = false
            }
        }
        .task(id: addedItemID) {
            guard let id = addedItemID else { return }
            defer { if addedItemID == id { addedItemID = nil } }
            fitResults(nil)
            focus.keyboard = true
            let index = search.reveal(id, in: clipboardManager.items)
            focus.index = index
            await Task.yield()
            guard !Task.isCancelled, let index, filteredItems.indices.contains(index), filteredItems[index].id == id else { return }
            scrollProxy?.scrollTo(id, anchor: .top)
        }
        .alert(lang.l("settings.clearAllConfirm"), isPresented: $showClearConfirm) {
            Button(lang.l("button.cancel"), role: .cancel) {}
            Button(lang.l("button.clear"), role: .destructive) {
                withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) { clipboardManager.clearAll() }
            }
        }
        .popupWindow(item: $diffPair) { pair in
            DiffViewerSheet(itemA: pair.itemA, itemB: pair.itemB)
        }
    }
}

final class ThumbnailWindow {
    private var last: (index: Int, revision: UUID)?

    func next(after index: Int, count: Int, revision: UUID) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        defer { last = (index, revision) }
        guard let last, last.revision == revision else { return nil }
        let stride = index - last.index
        guard abs(stride) == 1 else { return nil }
        let next = index + stride
        return (0..<count).contains(next) ? next : nil
    }
}

final class PanelRowFocus {
    enum Highlight: Equatable {
        case none, search, keyboard
    }

    var index: Int? { didSet { if index != oldValue { changed.send() } } }
    var keyboard = false { didSet { if keyboard != oldValue { changed.send() } } }
    var hovered: UUID? { didSet { if (hovered == nil) != (oldValue == nil) { changed.send() } } }
    let changed = PassthroughSubject<Void, Never>()

    func highlight(at row: Int) -> Highlight {
        guard row == index else { return .none }
        return keyboard ? .keyboard : hovered == nil ? .search : .none
    }
}

struct HistoryRowState: Equatable {
    let revision: UUID
    let id: UUID
    let compact: Bool
    let index: Int
    let committed: Bool
    let multiple: Bool
    let selected: Bool
    let unlocked: Bool
    let reduced: Bool
}

private struct HistoryRowSlot<Content: View>: View, Equatable {
    let state: HistoryRowState
    let focus: PanelRowFocus
    let onVisible: () -> Void
    @State private var highlight = PanelRowFocus.Highlight.none

    private func syncHighlight() {
        let next = focus.highlight(at: state.index)
        if next != highlight { highlight = next }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.focus === rhs.focus
    }

    @ViewBuilder var content: (PanelRowFocus.Highlight) -> Content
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
                content(highlight)
                    .onReceive(focus.changed) { syncHighlight() }
                    .onChange(of: state.index) { _ in syncHighlight() }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measurement.height = $0 }
            }
        }
        .onAppear {
            onVisible()
            syncHighlight()
            if offscreen { offscreen = false }
        }
        .onDisappear {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { offscreen = true }
        }
    }
}
