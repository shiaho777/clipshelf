import AppKit
import SwiftUI
import Carbon.HIToolbox

@MainActor
class QuickPastePanel: ObservableObject {
    static let shared = QuickPastePanel()

    private var panel: NSPanel?
    private var hostingController: NSHostingController<QuickPasteView>?
    private(set) var isVisible = false
    private weak var clipboardManager: ClipboardManager?
    private var clickMonitor: Any?
    private(set) var targetApp: NSRunningApplication?

    private init() {}

    func show(clipboardManager: ClipboardManager, target: NSRunningApplication?, at cursorLocation: NSPoint? = nil) {
        guard !isVisible else { return }
        let location = cursorLocation ?? CursorLocator.shared.cursorLocation() ?? defaultLocation()
        self.clipboardManager = clipboardManager
        self.targetApp = target

        Task { @MainActor [weak clipboardManager] in
            await clipboardManager?.refreshClipboardAndDrain()
        }

        let view = QuickPasteView(clipboardManager: clipboardManager) { [weak self] in
            self?.hide()
        } onPaste: { [weak self] item, plain in
            self?.pasteAndClose(item: item, asPlainText: plain)
        }
        let controller = NSHostingController(rootView: view)
        hostingController = controller

        let panelSize = NSSize(width: 320, height: 240)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let vibrantView = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        vibrantView.material = .hudWindow
        vibrantView.blendingMode = .behindWindow
        vibrantView.state = .active
        vibrantView.autoresizingMask = [.width, .height]
        let hostingView = controller.view
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.layer?.backgroundColor = .clear
        panel.contentView = vibrantView
        vibrantView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: vibrantView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: vibrantView.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: vibrantView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: vibrantView.trailingAnchor)
        ])

        panel.minSize = NSSize(width: 240, height: 160)
        panel.maxSize = NSSize(width: 400, height: 400)
        self.panel = panel

        let positioned = clampToScreen(location: location, panelSize: panelSize)
        panel.setFrameOrigin(positioned)

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let originalFrame = panel.frame
        let shrunkFrame = NSRect(
            x: originalFrame.midX - originalFrame.width * 0.48,
            y: originalFrame.midY - originalFrame.height * 0.46,
            width: originalFrame.width * 0.96,
            height: originalFrame.height * 0.96
        )
        panel.setFrame(shrunkFrame, display: false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(originalFrame, display: true)
        }

        isVisible = true

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }

    func hide(restoreFocus: Bool = true) {
        guard isVisible else { return }
        isVisible = false
        let hidingPanel = panel
        let originalFrame = panel?.frame ?? .zero
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel?.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                hidingPanel?.orderOut(nil)
                guard let self, self.panel === hidingPanel else { return }
                self.panel?.setFrame(originalFrame, display: false)
                self.panel?.alphaValue = 1
                self.panel = nil
                self.hostingController = nil
                self.clipboardManager?.releaseUnusedMemory()
            }
        })
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        let app = targetApp
        targetApp = nil
        if restoreFocus, NSWorkspace.shared.frontmostApplication == NSRunningApplication.current {
            app?.activate(options: .activateIgnoringOtherApps)
        }
    }

    private func pasteAndClose(item: ClipboardItem, asPlainText: Bool) {
        guard let cm = clipboardManager, let panel else { return }
        let target = targetApp
        let copyAndFinish: () -> Void = { [weak self] in
            guard let self, self.isVisible, self.panel === panel else { return }
            cm.pasteCoordinator.paste(item, to: target, asPlainText: asPlainText, beforeSending: {
                self.hide(restoreFocus: false)
            })
        }
        if item.isSensitive {
            Task { @MainActor in
                do {
                    try await BiometricAuthService.shared.authenticateForSession(
                        reason: LanguageManager.shared.l("biometric.unlockSensitive")
                    )
                } catch {
                    UserNotifier.shared.show(LanguageManager.shared.l("biometric.failed"), kind: .warning)
                    return
                }
                copyAndFinish()
            }
        } else {
            copyAndFinish()
        }
    }

    private func defaultLocation() -> NSPoint {
        let screen = NSScreen.main?.frame ?? .zero
        return NSPoint(x: screen.midX - 160, y: screen.midY - 120)
    }

    private func clampToScreen(location: NSPoint, panelSize: NSSize) -> NSPoint {
        let containing = NSScreen.screens.first { $0.frame.contains(location) }
        let screenFrame = (containing ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = location.x + 8
        var y = location.y - panelSize.height - 4
        if y < screenFrame.minY { y = location.y + 20 }
        return PopupPlacement.clamp(origin: NSPoint(x: x, y: y), size: panelSize, within: screenFrame)
    }
}

final class CursorLocator {
    static let shared = CursorLocator()

    func cursorLocation() -> NSPoint? {
        if let caret = axCaretLocation() { return caret }
        return NSEvent.mouseLocation
    }

    private func axCaretLocation() -> NSPoint? {
        let systemWideElement = AXUIElementCreateSystemWide()
        var focusedElement: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedUIElementAttribute as CFString, &focusedElement) == .success,
              let elementRef = focusedElement else { return nil }
        let element = elementRef as! AXUIElement

        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeVal = rangeValue else { return nil }

        let axValue = rangeVal as! AXValue
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }

        var boundsRef: CFTypeRef?
        let rangeParam = AXValueCreate(.cfRange, &range)
        guard let rangeParam,
              AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeParam, &boundsRef) == .success,
              let bounds = boundsRef else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(bounds as! AXValue, .cgRect, &rect) else { return nil }
        return NSPoint(x: rect.minX, y: rect.maxY)
    }
}

struct QuickPasteView: View {
    @ObservedObject var clipboardManager: ClipboardManager
    let onDismiss: () -> Void
    let onPaste: (ClipboardItem, Bool) -> Void
    @State private var hoveredIndex: Int?
    @State private var searchText = ""
    @State private var searchResults: [ClipboardItem]?
    @State private var isSearching = false
    @FocusState private var isFocused: Bool

    private let maxItems = 9

    var body: some View {
        VStack(spacing: 0) {
            SearchField(
                text: $searchText,
                placeholder: LanguageManager.shared.l("search.placeholder"),
                size: .compact,
                focus: $isFocused
            )

            Divider().opacity(0.3)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(IndexedClipboardItems(items: displayItems), id: \.element.id) { index, item in
                        quickRow(index: index, item: item)
                    }
                    if isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.vertical, 30)
                    } else if displayItems.isEmpty {
                        Text(LanguageManager.shared.l("search.noResults"))
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 30)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
            }

            Divider().opacity(0.3)
            Text(LanguageManager.shared.l("quickpaste.hint"))
                .font(.system(size: 10))
                .foregroundStyle(.quaternary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
        }
        .frame(minWidth: 300)
        .background(KeyboardShortcutHandler(
            onNumberPressed: { num in selectAndPaste(at: num) },
            onArrowPressed: { dir in moveHover(dir) },
            onEnterPressed: { plain in
                if let idx = hoveredIndex, idx < displayItems.count {
                    onPaste(displayItems[idx], plain)
                }
            },
            onEscPressed: {
                if !searchText.isEmpty {
                    searchText = ""
                } else {
                    onDismiss()
                }
            }
        ))
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isFocused = true
            }
        }
        .task(id: SearchRequest(query: searchText, revision: clipboardManager.historyRevision)) {
            hoveredIndex = nil
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                isSearching = false
                searchResults = nil
                return
            }
            isSearching = true
            searchResults = []
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            let snapshot = clipboardManager.searchSnapshot()
            let limit = maxItems
            let matches = await ClipboardSearchService.inBackground {
                ClipboardSearchService.search(query, limit: limit, snapshot: snapshot)
            }
            if !Task.isCancelled {
                searchResults = matches
                isSearching = false
            }
        }
    }

    private struct SearchRequest: Equatable {
        let query: String
        let revision: UInt64
    }

    private var displayItems: [ClipboardItem] {
        searchResults ?? Array(clipboardManager.items.prefix(maxItems))
    }

    @ViewBuilder
    private func quickRow(index: Int, item: ClipboardItem) -> some View {
        let isHovered = hoveredIndex == index
        let rawText = item.displayText
        let maskedText = (item.type == .text || item.type == .richText) && !item.isSensitive
            ? SecretMasker.masked(rawText) : nil
        let shownText = maskedText ?? rawText
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.quaternary)
                .frame(width: 16)

            SourceAppIcon(bundleID: item.sourceBundleID, size: 12)

            if item.type == .image {
                Image(systemName: "photo")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(OCRTextQuality.usableText(from: item.ocrText) ?? LanguageManager.shared.l("item.image"))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.primary.opacity(0.95))
                if item.isScreenshot {
                    TagBadge(LanguageManager.shared.l("item.screenshot"), color: .blue)
                }
            } else if item.type == .fileURL {
                Image(systemName: "folder.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange.opacity(0.75))
                Text(item.filePaths.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? item.content)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.95))
                    .lineLimit(1)
            } else if item.isSensitive {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange.opacity(0.8))
                Text(LanguageManager.shared.l("item.sensitive.title"))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            } else {
                if maskedText != nil {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange.opacity(0.7))
                }
                Text(shownText)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.primary.opacity(0.95))
                if item.type == .richText {
                    TagBadge("R", color: .blue)
                }
            }

            Spacer(minLength: 4)

            if item.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 7))
                    .foregroundColor(.orange.opacity(0.75))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.accentColor.opacity(0.1) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredIndex = hovering ? index : nil
        }
        .onTapGesture {
            onPaste(item, false)
        }
        .contextMenu {
            Button(LanguageManager.shared.l("action.copy")) {
                if item.isSensitive {
                    Task { @MainActor in
                        guard (try? await BiometricAuthService.shared.authenticateForSession(
                            reason: LanguageManager.shared.l("biometric.unlockSensitive")
                        )) != nil else { return }
                        _ = clipboardManager.copyToClipboard(item)
                    }
                } else {
                    _ = clipboardManager.copyToClipboard(item)
                }
            }
        }
    }

    private func moveHover(_ direction: Int) {
        let count = displayItems.count
        guard count > 0 else { return }
        let newIndex: Int
        if let current = hoveredIndex {
            newIndex = max(0, min(count - 1, current + direction))
        } else {
            newIndex = direction > 0 ? 0 : count - 1
        }
        hoveredIndex = newIndex
    }

    private func selectAndPaste(at num: Int) {
        guard num > 0 && num <= displayItems.count else { return }
        onPaste(displayItems[num - 1], false)
    }
}
