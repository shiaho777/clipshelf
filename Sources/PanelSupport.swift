import AppKit
import SwiftUI

extension NSPanel {
    func animateClipboardContent(appearing: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = contentView else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let scaleY: CGFloat = appearing ? 0.96 : 0.94
        let anchor = layer.anchorPoint
        let dx = (0.5 - anchor.x) * layer.bounds.width * 0.04
        let dy = ((view.isFlipped ? 0 : 1) - anchor.y) * layer.bounds.height * (1 - scaleY)
        let transform = CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), 0.96, scaleY, 1)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: appearing ? transform : CATransform3DIdentity)
        animation.toValue = NSValue(caTransform3D: appearing ? CATransform3DIdentity : transform)
        animation.duration = appearing ? 0.18 : 0.12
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
