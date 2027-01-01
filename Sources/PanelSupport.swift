import AppKit
import SwiftUI

enum ShelfMotion {
    static var open: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15 }
    static var close: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14 }

    static func resultHeight(_ count: Int?, preferred: CGFloat, minimum: CGFloat, compact: Bool) -> CGFloat {
        guard let count, count > 0, count < 3 else { return preferred }
        let chrome: CGFloat = compact ? 235 : 263
        return min(preferred, max(minimum, chrome + CGFloat(count) * 84))
    }
}

extension NSPanel {
    func animateClipboardContent(appearing: Bool, source: CGPoint? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = contentView else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let spring = appearing ? MochiSpring.standard : .close
        let duration = appearing ? 0.46 : ShelfMotion.close
        let frames = Int(ceil(duration * 120))
        let previous = layer.presentation()?.transform ?? CATransform3DIdentity
        let start = appearing ? 0.56 : previous.m11
        let end: CGFloat = appearing ? 1 : 0.78
        let anchor = layer.anchorPoint
        let direction: CGFloat = view.isFlipped ? 1 : -1
        let offset = source.map { point in
            CGPoint(x: min(frame.width / 2, max(-frame.width / 2, point.x - frame.midX)),
                    y: min(frame.height / 2, max(-frame.height / 2, point.y - frame.midY)))
        }
        let centerX = (0.5 - anchor.x) * layer.bounds.width
        let centerY = (0.5 - anchor.y) * layer.bounds.height
        let tilt: CGFloat = appearing && source == nil ? -direction * CGFloat.pi / 90 : 0
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = (0...frames).map { i -> NSValue in
            let elapsed = duration * Double(i) / Double(frames)
            let progress = i == frames ? CGFloat(1) : CGFloat(spring.progress(at: elapsed))
            let scale = start + (end - start) * progress
            let shift = appearing ? 64 * (1 - progress) : -56 * progress
            let dx = (offset?.x ?? 0) * (1 - scale)
            let travel = offset.map { -$0.y * (1 - scale) } ?? shift
            let transform = CGAffineTransform(translationX: centerX + dx, y: centerY + travel * direction)
                .rotated(by: tilt * (1 - progress))
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -centerX, y: -centerY)
            return NSValue(caTransform3D: CATransform3DMakeAffineTransform(transform))
        }
        animation.duration = duration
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
    var preferredHeight: CGFloat = WindowLayout.mainPanelSize.height
    private var targetHeight: CGFloat?
    let pressTargets = NSHashTable<MochiPressView>.weakObjects()
    private weak var activePress: MochiPressView?

    func endPress() {
        activePress?.releasePress()
        activePress = nil
    }

    override func resignKey() {
        endPress()
        super.resignKey()
    }

    func fitResults(_ count: Int?) {
        guard isVisible, !inLiveResize else { return }
        let height = ShelfMotion.resultHeight(count, preferred: preferredHeight, minimum: minSize.height, compact: frame.width < 396)
        guard height != targetHeight else { return }
        targetHeight = height
        var target = frame
        target.origin.y = target.maxY - height
        target.size.height = height
        guard frame != target else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            setFrame(target, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.05, 0.7, 0.1, 1)
                animator().setFrame(target, display: true)
            }
        }
    }

    func requestClose() {
        if delegate?.windowShouldClose?(self) != false { close() }
    }

    func rememberResize() {
        preferredHeight = frame.height
        targetHeight = nil
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            endPress()
            let targets = pressTargets.allObjects
            activePress = targets.first { $0.itemID == nil && $0.press(event.locationInWindow) }
                ?? targets.first { $0.itemID != nil && $0.press(event.locationInWindow) }
        case .leftMouseDragged:
            if activePress?.press(event.locationInWindow, dragging: true) == false { endPress() }
        case .leftMouseUp:
            endPress()
        default:
            break
        }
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
