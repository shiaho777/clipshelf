import AppKit

@MainActor
final class StatusItemController {
    static let shared = StatusItemController()

    private(set) var statusItem: NSStatusItem?
    private var smartPasteBadgeTask: Task<Void, Never>?
    private var warningBadgeTask: Task<Void, Never>?
    var isShowingSmartPasteBadge = false
    private(set) var isShowingWarningBadge = false

    func install(target: AnyObject, action: Selector) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "doc.on.clipboard",
                accessibilityDescription: LanguageManager.shared.l("status.item.normalDescription")
            )
            button.action = action
            button.target = target
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "ClipShelf"
        }
        statusItem = item
    }

    var onOpenPanel: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    func popUpMenu() {
        guard let item = statusItem else { return }
        let lang = LanguageManager.shared
        let menu = NSMenu()
        let open = NSMenuItem(
            title: lang.l("status.menu.open"),
            action: #selector(StatusItemController.menuOpen(_:)),
            keyEquivalent: ""
        )
        open.target = self
        open.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        let settings = NSMenuItem(
            title: lang.l("settings.title"),
            action: #selector(StatusItemController.menuSettings(_:)),
            keyEquivalent: ","
        )
        settings.target = self
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        let quit = NSMenuItem(
            title: lang.l("status.menu.quit"),
            action: #selector(StatusItemController.menuQuit(_:)),
            keyEquivalent: "q"
        )
        quit.target = self
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(open)
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(quit)
        item.popUpMenu(menu)
    }

    @objc private func menuOpen(_ sender: Any?) { onOpenPanel?() }
    @objc private func menuSettings(_ sender: Any?) { onOpenSettings?() }
    @objc private func menuQuit(_ sender: Any?) { onQuit?() }

    func showWarningBadge(_ message: String, restore: @escaping () -> Void) {
        guard let button = statusItem?.button else { return }
        warningBadgeTask?.cancel()
        smartPasteBadgeTask?.cancel()
        isShowingSmartPasteBadge = false
        isShowingWarningBadge = true
        button.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: message
        )
        button.title = ""
        button.toolTip = message
        warningBadgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isShowingWarningBadge = false
            button.toolTip = "ClipShelf"
            restore()
        }
    }

    func showSmartPasteBadge(_ adapterName: String) {
        guard let button = statusItem?.button else { return }
        guard !isShowingWarningBadge else { return }
        smartPasteBadgeTask?.cancel()
        isShowingSmartPasteBadge = true
        button.image = NSImage(
            systemSymbolName: "arrow.right.doc.on.clipboard",
            accessibilityDescription: LanguageManager.shared.l("settings.smartPaste")
        )
        button.title = " " + adapterName
        smartPasteBadgeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            isShowingSmartPasteBadge = false
            button.title = ""
            button.image = NSImage(
                systemSymbolName: "doc.on.clipboard",
                accessibilityDescription: LanguageManager.shared.l("status.item.normalDescription")
            )
        }
    }
}
