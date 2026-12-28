import AppKit
import SwiftUI
import Carbon.HIToolbox
import os
import Combine

#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    nonisolated override init() { super.init() }

    private let statusItemController = StatusItemController.shared
    private var cancellables = Set<AnyCancellable>()
    private var panel: FloatingPanel?
    var clipboardManager: ClipboardManager!
    let hotKeyManager = HotKeyManager.shared
    var pasteQueue: PasteQueue!
    var snippetManager: SnippetManager!
    var snippetExpansionMonitor: SnippetExpansionMonitor?
    private var panelTarget: NSRunningApplication?
#if canImport(Sparkle)
    private let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
#endif
    private var clickMonitor: Any?
    private var isPanelAnimating = false
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "App")
    private var queueObserver: Any?

    private let minPanelSize = NSSize(width: 300, height: 400)
    private let maxPanelSize = NSSize(width: 600, height: 800)
    private let defaultPanelSize = NSSize(width: WindowLayout.mainPanelSize.width, height: WindowLayout.mainPanelSize.height)
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        let bundleID = Bundle.main.bundleIdentifier ?? "com.nicebro.ClipShelf"
        let currentApp = NSRunningApplication.current
        let currentURL = Bundle.main.bundleURL
        let currentOrder = (currentApp.launchDate ?? Date(), currentApp.processIdentifier)
        let otherInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0 != currentApp && !$0.isTerminated }
        if let existing = otherInstances.first(where: {
            shouldYieldToDuplicate($0, currentURL: currentURL, currentOrder: currentOrder)
        }) {
            existing.activate(options: .activateIgnoringOtherApps)
            NSApp.terminate(nil)
            return
        }

        clipboardManager = ClipboardManager()
        restoreLaunchAtLoginIfNeeded()
        pasteQueue = PasteQueue.shared
        snippetManager = SnippetManager()
        checkAccessibilityPermission()
        
        statusItemController.install(target: self, action: #selector(togglePanel))
        statusItemController.onOpenPanel = { [weak self] in self?.showPanel() }
        statusItemController.onOpenSettings = { [weak self] in self?.openSettings() }
        statusItemController.onQuit = { NSApplication.shared.terminate(nil) }

        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.releaseHiddenPanel() }
            .store(in: &cancellables)

        hotKeyManager.onMainHotKey = { [weak self] in
            self?.togglePanel()
        }
        hotKeyManager.onQueueHotKey = { [weak self] in
            self?.pasteNextFromQueue()
        }
        hotKeyManager.onQuickPasteHotKey = { [weak self] in
            self?.toggleQuickPaste()
        }
        
        registerGlobalHotKey()

        if UserDefaults.standard.object(forKey: "snippetExpansionEnabled") == nil {
            UserDefaults.standard.set(true, forKey: "snippetExpansionEnabled")
        }
        let expansionEnabled = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in UserDefaults.standard.bool(forKey: "snippetExpansionEnabled") }
            .prepend(UserDefaults.standard.bool(forKey: "snippetExpansionEnabled"))
            .removeDuplicates()
        snippetManager.$snippets
            .map(SnippetExpansionMonitor.hasShortcut)
            .removeDuplicates()
            .combineLatest(expansionEnabled)
            .map { $0 && $1 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] needed in
                guard let self else { return }
                if needed {
                    let monitor = SnippetExpansionMonitor(snippetManager: self.snippetManager)
                    self.snippetExpansionMonitor = monitor
                    monitor.start()
                } else {
                    self.snippetExpansionMonitor?.stop()
                    self.snippetExpansionMonitor = nil
                }
            }
            .store(in: &cancellables)

        queueObserver = NotificationCenter.default.addObserver(
            forName: .init("PasteQueueChanged"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatusBarBadge() }
        }
        pasteQueue.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusBarBadge() }
        }.store(in: &cancellables)

        clipboardManager.$lastSmartPasteDescription
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] adapterName in
                self?.showSmartPasteBadge(adapterName)
            }
            .store(in: &cancellables)

        if ProcessInfo.processInfo.arguments.contains("-ClipShelfShowPanelOnLaunch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.showPanel()
            }
        }

        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-ClipShelfRenderPreview"),
           index + 1 < ProcessInfo.processInfo.arguments.count {
            let directory = ProcessInfo.processInfo.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.renderPreviewImages(to: directory)
                NSApp.terminate(nil)
            }
        }

        UserNotifier.shared.setBadgeRestore { [weak self] in
            self?.updateStatusBarBadge()
        }
        hotKeyManager.onRegistrationConflict = { [weak self] displayString in
            guard self != nil else { return }
            UserNotifier.shared.show(
                LanguageManager.shared.l("hotkey.conflict", displayString),
                kind: .warning,
                duration: 6.0
            )
        }
    }
    
    func applicationDidBecomeActive(_ notification: Notification) {
        guard let monitor = snippetExpansionMonitor, !monitor.isActive, AXIsProcessTrusted() else { return }
        monitor.start()
    }

    private func makePanel() -> FloatingPanel {
        let savedSize = loadPanelSize()
        let panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: savedSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.closeButton)?.isEnabled = true
        panel.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        panel.standardWindowButton(.zoomButton)?.isEnabled = false
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.delegate = self
        panel.isMovableByWindowBackground = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.minSize = minPanelSize
        panel.maxSize = maxPanelSize
        let controller = NSHostingController(
            rootView: MenuBarView(
                clipboardManager: clipboardManager,
                snippetManager: snippetManager,
                onPaste: { [weak self] item, plain in
                    self?.pasteFromPanel(item, asPlainText: plain) ?? false
                },
                onQueuePrepared: { [weak self] in
                    guard let self else { return }
                    let target = self.panelTarget
                    self.hidePanel()
                    target?.activate(options: .activateIgnoringOtherApps)
                },
                onOpenSettings: { [weak self] in self?.openSettings() },
                onOpenRulesTest: { [weak self] in self?.openSettings(tab: 1) }
            )
            .environmentObject(FrontmostAppInfo.shared)
        )
        if let contentView = panel.contentView {
            let vibrantView = NSVisualEffectView(frame: contentView.bounds)
            vibrantView.material = .hudWindow
            vibrantView.blendingMode = .behindWindow
            vibrantView.state = .active
            vibrantView.autoresizingMask = [.width, .height]
            let hostingView = controller.view
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            hostingView.layer?.backgroundColor = .clear
            contentView.addSubview(vibrantView)
            contentView.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.topAnchor.constraint(equalTo: contentView.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
                hostingView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
            ])
        } else {
            panel.contentViewController = controller
        }

        return panel
    }

    func openSettings(tab: Int = 0) {
        if tab > 0 {
            UserDefaults.standard.set(tab, forKey: "_settingsRequestedTab")
        }
        showPanel()
    }

    func registerGlobalHotKey() {
        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = UInt32(kEventHotKeyPressed)
        
        let handler: EventHandlerUPP = { _, event, userData -> OSStatus in
            guard let userData = userData, let event = event else { return OSStatus(eventNotHandledErr) }
            let appDelegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            
            if hotKeyID.signature == HotKeyManager.mainHotKeySignature {
                DispatchQueue.main.async {
                    appDelegate.hotKeyManager.onMainHotKey?()
                }
            } else if hotKeyID.signature == HotKeyManager.queueHotKeySignature {
                DispatchQueue.main.async {
                    appDelegate.hotKeyManager.onQueueHotKey?()
                }
            } else if hotKeyID.signature == HotKeyManager.quickPasteHotKeySignature {
                DispatchQueue.main.async {
                    appDelegate.hotKeyManager.onQuickPasteHotKey?()
                }
            }
            return noErr
        }
        
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, selfPtr, nil)
        if installStatus != noErr {
            logger.error("Failed to install global hotkey event handler: \(installStatus, privacy: .public)")
        }
        hotKeyManager.reregisterMainHotKey()
        hotKeyManager.reregisterQueueHotKey()
        hotKeyManager.reregisterQuickPasteHotKey()
    }
    
    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            if panel?.isVisible == true { hidePanel() }
            statusItemController.popUpMenu()
            return
        }
        if panel?.isVisible == true {
            hidePanel()
        } else {
            showPanel()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        hidePanel()
        return false
    }

    private func currentPasteTarget() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return front
        }
        if QuickPastePanel.shared.isVisible { return QuickPastePanel.shared.targetApp }
        return panel?.isVisible == true ? panelTarget : nil
    }

    private func showPanel() {
        guard let button = statusItemController.statusItem?.button, !isPanelAnimating else { return }
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        panelTarget = currentPasteTarget()
        QuickPastePanel.shared.hide(restoreFocus: false)
        FrontmostAppInfo.shared.bundleID = panelTarget?.bundleIdentifier
        FrontmostAppInfo.shared.appName = panelTarget?.localizedName

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clipboardManager.refreshClipboardAndDrain()
            self.clipboardManager.cleanupOldItems()
        }

        let panel = self.panel ?? makePanel()
        self.panel = panel
        let buttonRect = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
        let panelSize = panel.frame.size
        let x = buttonRect.midX - panelSize.width / 2
        let y = buttonRect.minY - panelSize.height - 4
        panel.setFrameOrigin(NSPoint(x: x, y: y))

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let originalFrame = panel.frame
        let shrunkFrame = NSRect(
            x: originalFrame.midX - originalFrame.width * 0.48,
            y: originalFrame.maxY - originalFrame.height * 0.96,
            width: originalFrame.width * 0.96,
            height: originalFrame.height * 0.96
        )
        panel.setFrame(shrunkFrame, display: false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(originalFrame, display: true)
        }

        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            if event.type == .leftMouseUp || event.type == .rightMouseUp {
                if ClipboardDragSession.isActive {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        if NSEvent.pressedMouseButtons == 0 {
                            ClipboardDragSession.end()
                        }
                    }
                }
                return
            }
            if ClipboardDragSession.isAlive || NSEvent.pressedMouseButtons != 0 { return }
            if !NSMouseInRect(NSEvent.mouseLocation, panel.frame, false) {
                self.hidePanel()
            }
        }
    }

    private func hidePanel() {
        guard let panel, panel.isVisible, !isPanelAnimating else { return }
        isPanelAnimating = true
        savePanelSize(panel.frame.size)
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        let originalFrame = panel.frame
        let shrunkFrame = NSRect(
            x: originalFrame.midX - originalFrame.width * 0.48,
            y: originalFrame.maxY - originalFrame.height * 0.94,
            width: originalFrame.width * 0.96,
            height: originalFrame.height * 0.94
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(shrunkFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                panel.orderOut(nil)
                self.clipboardManager.cancelThumbnailPrefetch()
                self.panelTarget = nil
                self.isPanelAnimating = false
                self.releaseHiddenPanel()
                if self.panel != nil {
                    panel.setFrame(originalFrame, display: false)
                    panel.alphaValue = 1
                }
            }
        })
    }
    
    private func releaseHiddenPanel() {
        guard let panel, !panel.isVisible, !isPanelAnimating, !PopupPresentation.hasVisiblePopup else { return }
        panel.contentView = nil
        self.panel = nil
        ImageCache.shared.clearAll()
        ClipboardItem.clearFilePathCache()
        ClipboardItemRow.clearCaches()
        ContentDetector.clearCaches()
        clipboardManager.releaseUnusedMemory()
    }

    private func pasteFromPanel(_ item: ClipboardItem, asPlainText: Bool) -> Bool {
        clipboardManager.pasteCoordinator.paste(
            item, to: panelTarget, asPlainText: asPlainText, beforeSending: hidePanel
        )
    }

    func pasteFromShortcut(_ item: ClipboardItem, asPlainText: Bool) -> Bool {
        clipboardManager.pasteCoordinator.paste(
            item, to: currentPasteTarget(), asPlainText: asPlainText, beforeSending: {
                if panel?.isVisible == true { hidePanel() }
                QuickPastePanel.shared.hide(restoreFocus: false)
            }
        )
    }

    func pasteNextFromQueue() {
        clipboardManager.pasteCoordinator.pasteNext(from: pasteQueue, to: currentPasteTarget())
    }

    func toggleQuickPaste() {
        if QuickPastePanel.shared.isVisible {
            QuickPastePanel.shared.hide()
        } else {
            let target = currentPasteTarget()
            if panel?.isVisible == true { hidePanel() }
            QuickPastePanel.shared.show(clipboardManager: clipboardManager, target: target)
        }
    }

    private func updateStatusBarBadge() {
        guard let button = statusItemController.statusItem?.button else { return }
        guard !statusItemController.isShowingSmartPasteBadge else { return }
        if pasteQueue.stackMode {
            button.image = NSImage(
                systemSymbolName: "square.stack.3d.up.fill",
                accessibilityDescription: LanguageManager.shared.l("queue.stackMode")
            )
            button.title = pasteQueue.remaining > 0 ? "\(pasteQueue.remaining)" : ""
        } else if pasteQueue.isActive {
            button.image = NSImage(
                systemSymbolName: "doc.on.clipboard.fill",
                accessibilityDescription: LanguageManager.shared.l("status.item.normalDescription")
            )
            button.title = "\(pasteQueue.remaining)"
        } else {
            button.image = NSImage(
                systemSymbolName: "doc.on.clipboard",
                accessibilityDescription: LanguageManager.shared.l("status.item.normalDescription")
            )
            button.title = ""
        }
    }

    @MainActor
    private func showSmartPasteBadge(_ adapterName: String) {
        guard !pasteQueue.isActive else { return }
        statusItemController.showSmartPasteBadge(adapterName)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.clipboardManager.lastSmartPasteDescription = nil
            self.updateStatusBarBadge()
        }
    }
    
    func checkAccessibilityPermission() {
        guard !AXIsProcessTrusted() else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func renderPreviewImages(to directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let dark = NSAppearance(named: .darkAqua)!
        func render<V: View>(_ view: V, size: NSSize, name: String) {
            let container = NSView(frame: NSRect(origin: .zero, size: size))
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1).cgColor
            let hosting = NSHostingView(rootView: view.environmentObject(FrontmostAppInfo.shared))
            hosting.frame = container.bounds
            hosting.appearance = dark
            container.appearance = dark
            container.addSubview(hosting)
            dark.performAsCurrentDrawingAppearance {
                container.layoutSubtreeIfNeeded()
                hosting.layoutSubtreeIfNeeded()
                guard let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) else { return }
                container.cacheDisplay(in: container.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else { return }
                try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
            }
        }
        render(
            MenuBarView(clipboardManager: clipboardManager, snippetManager: snippetManager),
            size: NSSize(width: 340, height: 520),
            name: "preview-history.png"
        )
        render(
            OnboardingView(onComplete: {}),
            size: NSSize(width: 340, height: 480),
            name: "preview-onboarding.png"
        )
        render(
            SettingsEmbeddedView(clipboardManager: clipboardManager, snippetManager: snippetManager, onBack: {}),
            size: NSSize(width: 340, height: 520),
            name: "preview-settings.png"
        )
    }
    
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme == "clipshelf" else { continue }
            handleURL(url)
        }
    }
    
    private func handleURL(_ url: URL) {
        guard let host = url.host else { return }
        switch host {
        case "search":
            showPanel()
        case "clear-sensitive":
            clipboardManager.clearSensitiveItems()
        case "open":
            showPanel()
        default:
            break
        }
    }
    

    func applicationWillTerminate(_ notification: Notification) {
        if let panel, panel.isVisible { savePanelSize(panel.frame.size) }
        clipboardManager?.prepareForTermination()
    }

    private func shouldYieldToDuplicate(
        _ other: NSRunningApplication,
        currentURL: URL,
        currentOrder: (Date, pid_t)
    ) -> Bool {
        let otherURL = other.bundleURL
        if otherURL == currentURL { return true }
        let currentIsDev = Self.isDevelopmentBuildURL(currentURL)
        let otherIsDev = otherURL.map(Self.isDevelopmentBuildURL) ?? false
        if currentIsDev != otherIsDev { return currentIsDev }
        let otherOrder = (other.launchDate ?? .distantPast, other.processIdentifier)
        return currentOrder > otherOrder
    }

    private static func isDevelopmentBuildURL(_ url: URL) -> Bool {
        let path = url.path
        return path.contains("/DerivedData/") || path.contains("/Build/Products/")
    }

    private func restoreLaunchAtLoginIfNeeded() {
        DispatchQueue.global(qos: .utility).async {
            let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "App")
            let service = LaunchAtLoginServiceFactory.defaultService()
            guard !service.isEnabled else { return }
            let prefsStore = JSONAppPreferencesStore(storageDirectory: AppStoragePaths.defaultStorageDirectory())
            guard (try? prefsStore.loadLaunchAtLogin()) == true else { return }
            do {
                try service.setEnabled(true)
            } catch {
                logger.error("Failed to restore launch-at-login: \(error.localizedDescription)")
            }
        }
    }

    private func loadPanelSize() -> NSSize {
        let w = UserDefaults.standard.double(forKey: "panelWidth")
        let h = UserDefaults.standard.double(forKey: "panelHeight")
        guard w >= minPanelSize.width, h >= minPanelSize.height else { return defaultPanelSize }
        return NSSize(
            width: min(w, maxPanelSize.width),
            height: min(h, maxPanelSize.height)
        )
    }

    private func savePanelSize(_ size: NSSize) {
        UserDefaults.standard.set(size.width, forKey: "panelWidth")
        UserDefaults.standard.set(size.height, forKey: "panelHeight")
    }
}

if CommandLine.arguments.count == 2, CommandLine.arguments[1] == OCRWorker.argument {
    OCRWorker.run()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
