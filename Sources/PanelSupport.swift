import AppKit
import SwiftUI

enum ShelfMotion {
    static var open: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14 }
    static var close: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.1 }
}

extension NSPanel {
    func animateClipboardContent(appearing: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = contentView else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let scale: CGFloat = 0.98
        let anchor = layer.anchorPoint
        let dx = (0.5 - anchor.x) * layer.bounds.width * (1 - scale)
        let dy = ((view.isFlipped ? 0 : 1) - anchor.y) * layer.bounds.height * (1 - scale)
        let transform = CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), scale, scale, 1)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: appearing ? transform : layer.presentation()?.transform ?? CATransform3DIdentity)
        animation.toValue = NSValue(caTransform3D: appearing ? CATransform3DIdentity : transform)
        animation.duration = appearing ? ShelfMotion.open : ShelfMotion.close
        animation.timingFunction = CAMediaTimingFunction(name: appearing ? .easeOut : .easeIn)
        layer.add(animation, forKey: "clipboardScale")
    }

    func disposeClipboardPanel() {
        delegate = nil
        makeFirstResponder(nil)
        contentView = nil
        close()
    }
}

class FloatingPanel: NSPanel {
    weak var shortcuts: KeyboardHandlerView?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let editor = firstResponder as? NSTextView,
           editor.isFieldEditor, !editor.hasMarkedText(),
           shortcuts?.handleShortcut(event, editing: event.keyCode != 49 || !editor.string.isEmpty) == true {
            return
        }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FrontmostAppInfo: ObservableObject {
    static let shared = FrontmostAppInfo()
    @Published var bundleID: String?
    @Published var appName: String?
}

private struct FrontmostAppInfoKey: EnvironmentKey {
    static let defaultValue: FrontmostAppInfo = .shared
}

extension EnvironmentValues {
    var frontmostAppInfo: FrontmostAppInfo {
        get { self[FrontmostAppInfoKey.self] }
        set { self[FrontmostAppInfoKey.self] = newValue }
    }
}
