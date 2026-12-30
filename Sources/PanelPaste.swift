import AppKit
import Carbon.HIToolbox

enum PanelAction {
    case select
    case copy
    case copyPlainText

    static func selection(plainText: Bool) -> Self {
        plainText ? .copyPlainText : .select
    }

    static func click(_ event: NSEvent?) -> Self {
        guard let event, event.type == .leftMouseDown || event.type == .leftMouseUp else { return .select }
        return selection(plainText: event.modifierFlags.contains(.option))
    }

    func shouldPaste(enabled: Bool, trusted: Bool) -> Bool {
        self == .select && enabled && trusted
    }
}

enum AutoPaste {
    static let key = "autoPasteOnSelection"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    @MainActor
    static func openAccessibilitySettings() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PanelPaste {
    let targetPID: pid_t
    let changeCount: Int
    let deadline: ContinuousClock.Instant

    init(targetPID: pid_t, changeCount: Int, now: ContinuousClock.Instant = .now) {
        self.targetPID = targetPID
        self.changeCount = changeCount
        self.deadline = now.advanced(by: .milliseconds(750))
    }

    enum Outcome {
        case sent
        case cancelled
        case clipboardChanged
        case manual
    }

    @MainActor
    func deliver(
        frontmost: () -> pid_t?,
        targetRunning: () -> Bool,
        currentChangeCount: () -> Int,
        canPost: () -> Bool,
        send: (pid_t) -> Bool
    ) async -> Outcome {
        while !Task.isCancelled {
            guard .now < deadline, targetRunning() else { return .manual }
            if let pid = frontmost() {
                if pid == targetPID {
                    guard canPost(), !Task.isCancelled, targetRunning(), frontmost() == targetPID else { return .manual }
                    guard currentChangeCount() == changeCount else { return .clipboardChanged }
                    return send(targetPID) ? .sent : .manual
                }
                guard pid == ProcessInfo.processInfo.processIdentifier else { return .manual }
            }
            do {
                try await Task.sleep(for: .milliseconds(12))
            } catch {
                return .cancelled
            }
        }
        return .cancelled
    }

    static func postCommandV(to pid: pid_t) -> Bool {
        let key = CGKeyCode(kVK_ANSI_V)
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}
