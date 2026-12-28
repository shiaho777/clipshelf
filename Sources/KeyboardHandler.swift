import SwiftUI
import AppKit

struct KeyboardShortcutHandler: NSViewRepresentable {
    var onNumberPressed: ((Int) -> Void)? = nil
    var onArrowPressed: ((Int) -> Void)? = nil
    var onEnterPressed: ((Bool) -> Void)? = nil
    var onEscPressed: (() -> Void)? = nil
    var onTabPressed: (() -> Void)? = nil
    var onSpacePressed: (() -> Void)? = nil
    var onEditPressed: (() -> Void)? = nil
    
    func makeNSView(context: Context) -> KeyboardHandlerView {
        let view = KeyboardHandlerView()
        view.onNumberPressed = onNumberPressed
        view.onArrowPressed = onArrowPressed
        view.onEnterPressed = onEnterPressed
        view.onEscPressed = onEscPressed
        view.onTabPressed = onTabPressed
        view.onSpacePressed = onSpacePressed
        view.onEditPressed = onEditPressed
        return view
    }
    
    func updateNSView(_ nsView: KeyboardHandlerView, context: Context) {
        nsView.onNumberPressed = onNumberPressed
        nsView.onArrowPressed = onArrowPressed
        nsView.onEnterPressed = onEnterPressed
        nsView.onEscPressed = onEscPressed
        nsView.onTabPressed = onTabPressed
        nsView.onSpacePressed = onSpacePressed
        nsView.onEditPressed = onEditPressed
    }
}

class KeyboardHandlerView: NSView {
    var onNumberPressed: ((Int) -> Void)?
    var onArrowPressed: ((Int) -> Void)?
    var onEnterPressed: ((Bool) -> Void)?
    var onEscPressed: (() -> Void)?
    var onTabPressed: (() -> Void)?
    var onSpacePressed: (() -> Void)?
    var onEditPressed: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        guard let window else { return }
        (window as? FloatingPanel)?.shortcuts = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowFocusChanged),
            name: NSWindow.didBecomeKeyNotification, object: window
        )
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let panel = window as? FloatingPanel, panel.shortcuts === self {
            panel.shortcuts = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowFocusChanged() {
        guard let window, window.firstResponder is NSWindow || (window.firstResponder as? NSView)?.acceptsFirstResponder == false else {
            return
        }
        window.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if !handleShortcut(event, editing: false) {
            super.keyDown(with: event)
        }
    }

    func handleShortcut(_ event: NSEvent, editing: Bool) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let code = event.keyCode
        if flags == .command, let onNumberPressed,
           let index = [18, 19, 20, 21, 23, 22, 26, 28, 25].firstIndex(of: Int(code)) {
            onNumberPressed(index + 1)
            return true
        }
        if (code == 36 || code == 76), flags.isEmpty || flags == .shift, let onEnterPressed {
            onEnterPressed(flags.contains(.shift))
            return true
        }
        guard flags.isEmpty else { return false }
        switch code {
        case 126, 125:
            guard let onArrowPressed else { return false }
            onArrowPressed(code == 126 ? -1 : 1)
        case 53:
            guard let onEscPressed else { return false }
            onEscPressed()
        case 48:
            guard let onTabPressed else { return false }
            onTabPressed()
        case 49:
            guard !editing, let onSpacePressed else { return false }
            onSpacePressed()
        case 14:
            guard !editing, let onEditPressed else { return false }
            onEditPressed()
        default:
            return false
        }
        return true
    }
}
