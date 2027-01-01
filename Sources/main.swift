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
    private var panelTarget: NSRunningApplication?
    private var pendingPaste: Task<Void, Never>?
#if canImport(Sparkle)
    private let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
#endif
    private var clickMonitor: Any?
    private var isPanelAnimating = false
    private let navigation = PanelNavigation()
    private var pendingSettings = false
    private var reopenAfterClose = false
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "App")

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

        registerGlobalHotKey()

        clipboardManager.$lastSmartPasteDescription
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] adapterName in
                self?.statusItemController.showSmartPasteBadge(adapterName)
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

        hotKeyManager.onRegistrationConflict = { [weak self] displayString in
            guard self != nil else { return }
            UserNotifier.shared.show(
                LanguageManager.shared.l("hotkey.conflict", displayString),
                kind: .warning,
                duration: 6.0
            )
        }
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
        panel.isRestorable = false
        panel.preferredHeight = savedSize.height
        panel.titlebarSeparatorStyle = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        panel.standardWindowButton(.zoomButton)?.isEnabled = false
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.delegate = self
        panel.isMovableByWindowBackground = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.minSize = minPanelSize
        panel.maxSize = maxPanelSize
        let hostingView = NSHostingView(
            rootView: MenuBarView(
                clipboardManager: clipboardManager,
                initialWidth: savedSize.width,
                onAction: { [weak self] item, action in
                    self?.copyFromPanel(item, action: action) ?? false
                },
                navigation: navigation,
                fitResults: { [weak panel] count in panel?.fitResults(count) }
            )
            .environmentObject(FrontmostAppInfo.shared)
        )
        if let contentView = panel.contentView {
            hostingView.sizingOptions = []
            hostingView.frame = contentView.bounds
            hostingView.autoresizingMask = [.width, .height]
            contentView.addSubview(hostingView)
        } else {
            panel.contentView = hostingView
        }

        return panel
    }

    func openSettings() {
        if isPanelAnimating {
            pendingSettings = true
            return
        }
        navigation.openSettings()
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
            
            guard hotKeyID.signature == HotKeyManager.mainHotKeySignature,
                  hotKeyID.id == HotKeyManager.mainHotKeyID else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async {
                appDelegate.hotKeyManager.onMainHotKey?()
            }
            return noErr
        }
        
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, selfPtr, nil)
        if installStatus != noErr {
            logger.error("Failed to install global hotkey event handler: \(installStatus, privacy: .public)")
        }
        hotKeyManager.reregisterMainHotKey()
    }
    
    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            if panel?.isVisible == true { hidePanel() }
            statusItemController.popUpMenu()
            return
        }
        if isPanelAnimating {
            reopenAfterClose.toggle()
        } else if panel?.isVisible == true {
            hidePanel()
        } else {
            showPanel()
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let resized = notification.object as? FloatingPanel, resized === panel else { return }
        resized.rememberResize()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        hidePanel()
        return false
    }

    private func showPanel() {
        guard let button = statusItemController.statusItem?.button, !isPanelAnimating else { return }
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        pendingPaste?.cancel()
        pendingPaste = nil
        let front = NSWorkspace.shared.frontmostApplication
        panelTarget = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        FrontmostAppInfo.shared.bundleID = panelTarget?.bundleIdentifier
        FrontmostAppInfo.shared.appName = panelTarget?.localizedName

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clipboardManager.refreshClipboardAndDrain()
            self.clipboardManager.cleanupOldItems()
        }

        if panel == nil { clipboardManager.prefetchThumbnails(for: clipboardManager.items) }
        let panel = self.panel ?? autoreleasepool { makePanel() }
        self.panel = panel
        let buttonRect = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
        let panelSize = panel.frame.size
        let x = buttonRect.midX - panelSize.width / 2
        let y = buttonRect.minY - panelSize.height - 4
        let screen = button.window?.screen?.visibleFrame ?? PopupPlacement.screenFrame(for: buttonRect)
        panel.setFrameOrigin(PopupPlacement.clamp(origin: NSPoint(x: x, y: y), size: panelSize, within: screen))

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        panel.contentView?.layoutSubtreeIfNeeded()
        panel.animateClipboardContent(appearing: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ShelfMotion.open
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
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

    private func hidePanel(afterClose: (() -> Void)? = nil) {
        guard let panel, panel.isVisible, !isPanelAnimating else { return }
        isPanelAnimating = true
        savePanelSize(CGSize(width: panel.frame.width, height: panel.preferredHeight))
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        panel.animateClipboardContent(appearing: false)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = ShelfMotion.close
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                autoreleasepool { panel.orderOut(nil) }
                self.clipboardManager.cancelThumbnailPrefetch()
                self.panelTarget = nil
                self.isPanelAnimating = false
                self.releaseHiddenPanel()
                if self.panel != nil {
                    panel.alphaValue = 1
                }
                let reopen = self.reopenAfterClose
                self.reopenAfterClose = false
                if self.pendingSettings {
                    self.pendingSettings = false
                    self.openSettings()
                } else if reopen {
                    self.showPanel()
                } else {
                    afterClose?()
                }
            }
        })
    }
    
    private func releaseHiddenPanel() {
        guard let panel, !panel.isVisible, !isPanelAnimating, !PopupPresentation.hasVisiblePopup else { return }
        self.panel = nil
        autoreleasepool { panel.disposeClipboardPanel() }
        if navigation.showsSettings { navigation.showsSettings = false }
        ImageCache.shared.clearAll()
        ClipboardItem.clearFilePathCache()
        ClipboardItemRow.clearCaches()
        ContentDetector.clearCaches()
        clipboardManager.releaseUnusedMemory()
    }

    private func copyFromPanel(_ item: ClipboardItem, action: PanelAction) -> Bool {
        guard panel?.isVisible == true, !isPanelAnimating else { return false }
        let target = panelTarget
        guard clipboardManager.copyToClipboard(
            item, asPlainText: action == .copyPlainText, formattingFor: target?.bundleIdentifier
        ) else { return false }

        let count = clipboardManager.pasteboardChangeCount
        if let target, !target.isTerminated,
           action.shouldPaste(enabled: AutoPaste.enabled, trusted: AXIsProcessTrusted()) {
            let request = PanelPaste(targetPID: target.processIdentifier, changeCount: count)
            hidePanel { [weak self] in
                self?.pasteAfterClosing(request, target: target)
            }
        } else {
            hidePanel()
        }
        if NSApp.isActive { target?.activate(options: .activateIgnoringOtherApps) }
        return true
    }

    private func pasteAfterClosing(_ request: PanelPaste, target: NSRunningApplication) {
        pendingPaste = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await request.deliver(
                frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                targetRunning: { !target.isTerminated },
                currentChangeCount: { self.clipboardManager.pasteboardChangeCount },
                canPost: { AutoPaste.enabled && AXIsProcessTrusted() && !IsSecureEventInputEnabled() },
                send: PanelPaste.postCommandV
            )
            guard !Task.isCancelled else { return }
            self.pendingPaste = nil
            switch result {
            case .sent, .cancelled: break
            case .clipboardChanged:
                UserNotifier.shared.show(LanguageManager.shared.l("paste.changed"), kind: .warning)
            case .manual:
                UserNotifier.shared.show(LanguageManager.shared.l("paste.manual"), kind: .warning)
            }
        }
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
            MenuBarView(clipboardManager: clipboardManager),
            size: WindowLayout.mainPanelSize,
            name: "preview-history.png"
        )
        render(
            OnboardingView(onComplete: {}),
            size: NSSize(width: 340, height: 480),
            name: "preview-onboarding.png"
        )
        render(
            SettingsEmbeddedView(clipboardManager: clipboardManager, onBack: {}),
            size: WindowLayout.mainPanelSize,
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
        pendingPaste?.cancel()
        if let panel, panel.isVisible { savePanelSize(CGSize(width: panel.frame.width, height: panel.preferredHeight)) }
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
        if w == 340 && h == 480 { return defaultPanelSize }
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
