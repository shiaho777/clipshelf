import AppKit
import SwiftUI

enum ShelfMotion {
    static var open: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15 }
    static var close: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14 }

    static func cornerRadius(compact: Bool) -> CGFloat {
        compact ? 26 : 34
    }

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
        if appearing, self is FloatingPanel, layer.mask == nil {
            let radius = ShelfMotion.cornerRadius(compact: view.bounds.width < 396)
            let mask = CAShapeLayer()
            mask.frame = layer.bounds
            mask.contentsScale = backingScaleFactor
            mask.path = MochiRectangle(radius: radius).path(in: mask.bounds).cgPath
            let corners = CAKeyframeAnimation(keyPath: "path")
            corners.duration = duration
            corners.values = (0...frames).map { i in
                let t = duration * Double(i) / Double(frames)
                let extra = i == frames ? 0 : 42 * (1 - spring.progress(at: t))
                return MochiRectangle(radius: radius + extra).path(in: mask.bounds).cgPath
            }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak layer, weak mask] in
                if let mask, layer?.mask === mask { layer?.mask = nil }
            }
            layer.mask = mask
            mask.add(corners, forKey: "clipboardCorners")
            CATransaction.commit()
        }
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
        if let panel = self as? FloatingPanel {
            panel.endPress()
            panel.shortcuts?.detach()
            for target in panel.pressTargets.allObjects { target.update = nil }
            panel.pressTargets.removeAllObjects()
        }
        makeFirstResponder(nil)
        unregisterDraggedTypes()
        contentView?.layer?.removeAllAnimations()
        for view in contentView?.subviews ?? [] {
            view.removeFromSuperview()
        }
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

    func scrollToRow(_ id: UUID, anchor: CGFloat) -> Bool {
        guard let row = pressTargets.allObjects.first(where: { $0.itemID == id && !$0.isHiddenOrHasHiddenAncestor }),
              let scroll = row.enclosingScrollView, let document = scroll.documentView, document.isFlipped else { return false }
        let clip = scroll.contentView
        let rect = row.convert(row.bounds, to: document)
        guard rect.height > 0, clip.bounds.height > 0 else { return false }
        var proposed = clip.bounds
        proposed.origin.y = rect.minY - (proposed.height - rect.height) * anchor
        let origin = clip.constrainBoundsRect(proposed).origin
        if abs(origin.y - clip.bounds.origin.y) > 0.25 {
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }
        return true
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

struct PanelSearchField: NSViewRepresentable {
    @Binding var text: String
    let reduceMotion: Bool
    let theme: ShelfTheme

    struct Field: View {
        @Binding var text: String
        let reduced: Bool
        let theme: ShelfTheme
        let update: (Bool, Bool) -> Void
        @FocusState private var focused: Bool
        @State private var pulse = false

        var body: some View {
            SearchField(text: $text, reduceMotion: reduced, focus: $focused, scalesOnFocus: false)
                .environment(\.shelfTheme, theme)
                .tint(theme.primary)
                .accentColor(theme.primary)
                .task {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    focused = true
                }
                .onChange(of: focused) { update($0, pulse) }
                .onChange(of: pulse) { update(focused, $0) }
                .onChange(of: reduced) { _ in update(focused, pulse) }
                .task(id: text) {
                    guard !text.isEmpty && !reduced else { pulse = false; return }
                    pulse = true
                    do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                    pulse = false
                }
        }
    }

    final class Host: NSView {
        var field: NSHostingView<Field>?
        private var scale: CGFloat = 1
        private var pulsing = false

        override func layout() {
            super.layout()
            field?.frame = bounds
            applyScale(spring: nil)
        }

        func update(focused: Bool, pulse: Bool, reduced: Bool) {
            let target: CGFloat = reduced ? 1 : (focused ? 1 : 0.985) * (pulse ? 1.026 : 1)
            let spring: MochiSpring = pulsing == pulse ? .control : .fast
            pulsing = pulse
            guard scale != target || reduced else { return }
            scale = target
            applyScale(spring: reduced || window == nil ? nil : spring)
        }

        private func applyScale(spring: MochiSpring?) {
            guard let layer = field?.layer else { return }
            let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width
            let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
            let target = CATransform3DMakeAffineTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: x * (1 - scale), ty: y * (1 - scale)))
            guard !CATransform3DEqualToTransform(layer.transform, target) else { return }
            let from = layer.presentation()?.transform ?? layer.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            if let spring {
                let animation = CASpringAnimation(keyPath: "transform")
                animation.stiffness = spring.stiffness
                animation.damping = spring.damping
                animation.fromValue = NSValue(caTransform3D: from)
                animation.toValue = NSValue(caTransform3D: target)
                animation.duration = animation.settlingDuration
                layer.add(animation, forKey: "searchScale")
            } else {
                layer.removeAnimation(forKey: "searchScale")
            }
            CATransaction.commit()
        }
    }

    private func content(in host: Host) -> Field {
        Field(text: $text, reduced: reduceMotion, theme: theme) { [weak host, reduceMotion] focused, pulse in
            host?.update(focused: focused, pulse: pulse, reduced: reduceMotion)
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host()
        let field = NSHostingView(rootView: content(in: host))
        field.sizingOptions = []
        field.wantsLayer = true
        host.field = field
        host.addSubview(field)
        host.update(focused: false, pulse: false, reduced: reduceMotion)
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.field?.rootView = content(in: host)
    }
}
