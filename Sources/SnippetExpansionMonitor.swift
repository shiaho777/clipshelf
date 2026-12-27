import AppKit
import Carbon.HIToolbox
import os

@MainActor
final class SnippetExpansionMonitor {
    private let snippetManager: SnippetManager
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "SnippetExpansion")

    private(set) var isActive: Bool = false

    private var inputBuffer = ""
    private let maxBufferLength = 64

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private static let syntheticEventMarker: Int64 = 0x4353

    init(snippetManager: SnippetManager) {
        self.snippetManager = snippetManager
    }

    deinit {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    nonisolated static func hasShortcut(_ snippets: [Snippet]) -> Bool {
        snippets.contains { $0.shortcut?.isEmpty == false }
    }

    func start() {
        guard eventTap == nil else { return }

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard type == .keyDown, let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<SnippetExpansionMonitor>.fromOpaque(refcon).takeUnretainedValue()
                return MainActor.assumeIsolated { monitor.handleEvent(event) }
            },
            userInfo: refcon
        ) else {
            logger.warning("Failed to create CGEvent tap — Accessibility permission may be missing")
            isActive = false
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source = runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        isActive = true
        logger.info("Snippet expansion monitor started")
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        inputBuffer = ""
        isActive = false
    }

    func handleEvent(_ event: CGEvent) -> Unmanaged<CGEvent> {
        let original = Unmanaged.passUnretained(event)
        guard !snippetManager.snippets.isEmpty else {
            inputBuffer = ""
            return original
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMarker {
            return original
        }
        if IsSecureEventInputEnabled() {
            inputBuffer = ""
            return original
        }
        let flags = event.flags
        guard !flags.contains(.maskCommand), !flags.contains(.maskControl) else { return original }
        if Self.resetKeys.contains(Int(event.getIntegerValueField(.keyboardEventKeycode))) {
            inputBuffer = ""
            return original
        }
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        guard length > 0, length <= chars.count else { return original }
        inputBuffer.append(String(utf16CodeUnits: chars, count: length))
        if inputBuffer.count > maxBufferLength {
            inputBuffer = String(inputBuffer.suffix(maxBufferLength))
        }
        if let match = findMatch(), let shortcut = match.shortcut {
            deleteBackward(count: shortcut.count)
            insertText(match.content)
            inputBuffer = ""
        }
        return original
    }

    private func findMatch() -> Snippet? {
        for snippet in snippetManager.snippets {
            guard let shortcut = snippet.shortcut, !shortcut.isEmpty else { continue }
            if inputBuffer.hasSuffix(shortcut) {
                return snippet
            }
        }
        return nil
    }

    private static let resetKeys: Set<Int> = [
        kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape, kVK_Tab,
        kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Delete,
    ]

    private func deleteBackward(count: Int) {
        for _ in 0..<count {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                down.post(tap: .cgAnnotatedSessionEventTap)
                up.post(tap: .cgAnnotatedSessionEventTap)
            }
        }
    }

    private func insertText(_ template: String) {
        NotificationCenter.default.post(name: .clipboardSuppressCapture, object: nil)
        let pb = NSPasteboard.general
        let savedTypes = pb.types ?? []
        var savedData: [(NSPasteboard.PasteboardType, Data)] = []
        for type in savedTypes where type != .string {
            if let data = pb.data(forType: type) {
                savedData.append((type, data))
            }
        }
        let clipboardText = pb.string(forType: .string) ?? ""

        let (expanded, cursorBackCount) = SnippetVariableEngine.expand(
            template: template,
            clipboardText: clipboardText
        )

        pb.clearContents()
        pb.setString(expanded, forType: .string)
        let expandedChangeCount = pb.changeCount

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            down.post(tap: .cgAnnotatedSessionEventTap)
            up.post(tap: .cgAnnotatedSessionEventTap)
        }

        if cursorBackCount > 0 {
            for _ in 0..<cursorBackCount {
                if let down = CGEvent(keyboardEventSource: nil,
                                     virtualKey: CGKeyCode(kVK_LeftArrow),
                                     keyDown: true),
                   let up = CGEvent(keyboardEventSource: nil,
                                   virtualKey: CGKeyCode(kVK_LeftArrow),
                                   keyDown: false) {
                    down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    down.post(tap: .cgAnnotatedSessionEventTap)
                    up.post(tap: .cgAnnotatedSessionEventTap)
                }
            }
        }

        let oldContents = clipboardText
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard pb.changeCount == expandedChangeCount else { return }
            NotificationCenter.default.post(name: .clipboardSuppressCapture, object: nil)
            pb.clearContents()
            if !oldContents.isEmpty {
                pb.setString(oldContents, forType: .string)
            }
            for (type, data) in savedData {
                pb.setData(data, forType: type)
            }
        }
    }
}
