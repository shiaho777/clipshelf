import SwiftUI
import AppKit

struct MochiSpring {
    let stiffness: Double
    let ratio: Double

    init(_ stiffness: Double, _ ratio: Double) {
        self.stiffness = stiffness
        self.ratio = ratio
    }

    init(response: Double, ratio: Double) {
        self.init(pow(2 * .pi / response, 2), ratio)
    }

    var damping: Double { 2 * ratio * sqrt(stiffness) }

    var animation: Animation {
        .interpolatingSpring(mass: 1, stiffness: stiffness, damping: damping)
    }

    func progress(at time: Double) -> Double {
        advance(position: 0, velocity: 0, target: 1, by: max(0, time)).0
    }

    static let fast = MochiSpring(800, 0.6)
    static let standard = MochiSpring(380, 0.8)
    static let slow = MochiSpring(200, 0.8)
    static let close = MochiSpring(608, 1)
    static let press = MochiSpring(response: 0.24, ratio: 0.62)
    static let follow = MochiSpring(response: 0.3, ratio: 0.7)
    static let control = MochiSpring(response: 0.34, ratio: 0.86)
    static let down = MochiSpring(response: 0.22, ratio: 0.62)
    static let release = MochiSpring(response: 0.38, ratio: 0.62)
}

struct MochiRectangle: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let half = min(rect.width, rect.height) / 2
        guard half > 0, half.isFinite else { return Path() }
        let r = min(half, max(0, radius))
        guard r > 0 else { return Path(rect) }
        if rect.width == rect.height && r == half { return Path(ellipseIn: rect) }
        let extensionFactor = 0.5286651
        let ratio = min(1, (half / r - 1) / extensionFactor)
        let curvature = 1 + 0.0732051 * ratio
        let angle = CGFloat.pi / 4 * (1 - 5.0 / 9 * ratio)
        let shift = (1 - 1 / curvature) / sqrt(2.0)
        let sine = sin(angle)
        let cosine = cos(angle)
        let x = shift + sine / curvature
        let y = 1 - shift - cosine / curvature
        let tangent = x - y * cosine / sine
        func controls(_ length: CGFloat) -> (extent: CGFloat, handle: CGFloat) {
            let fraction = extensionFactor * (0.75 + 0.25 * ratio)
            let available = min(1, (length / (2 * r) - 1) / (ratio == 0 ? fraction : extensionFactor))
            let extent = fraction * available
            let handle = tangent - 1.5 * (1 + 0.0732051 * available) * y * y / (sine * sine * sine)
            return (extent, max(-extent, handle))
        }
        let horizontal = controls(rect.width)
        let vertical = controls(rect.height)
        var path = Path()
        for i in 0..<4 {
            let start = i.isMultiple(of: 2) ? horizontal : vertical
            let end = i.isMultiple(of: 2) ? vertical : horizontal
            func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
                let dx = r * (1 - u)
                let dy = r * v
                switch i {
                case 0: return CGPoint(x: rect.maxX - dx, y: rect.minY + dy)
                case 1: return CGPoint(x: rect.maxX - dy, y: rect.maxY - dx)
                case 2: return CGPoint(x: rect.minX + dx, y: rect.maxY - dy)
                default: return CGPoint(x: rect.minX + dy, y: rect.minY + dx)
                }
            }
            let from = point(-start.extent, 0)
            if i == 0 { path.move(to: from) } else { path.addLine(to: from) }
            let rotation = CGFloat(i) * .pi / 2
            let startCurve = start.extent > 0
            let endCurve = end.extent > 0
            if startCurve {
                path.addCurve(to: point(x, y), control1: point(start.handle, 0), control2: point(tangent, 0))
            }
            path.addArc(center: point(shift, 1 - shift), radius: r / curvature,
                        startAngle: .radians(rotation - .pi / 2 + (startCurve ? angle : 0)),
                        endAngle: .radians(rotation - (endCurve ? angle : 0)), clockwise: false)
            if endCurve {
                path.addCurve(to: point(1, 1 + end.extent), control1: point(1, 1 - tangent), control2: point(1, 1 - end.handle))
            }
        }
        path.closeSubpath()
        return path
    }
}

extension Color {
    init(shelfRGB value: Int) {
        self.init(.sRGB, red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }

    static func shelf(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

enum ShelfTheme: String, CaseIterable {
    case ocean, coast, iris, mint, system

    static let key = "shelf.theme"
    var primary: Color {
        switch self {
        case .ocean, .coast: return .shelf(0x2156e8, 0xb7c5ff)
        case .iris: return .shelf(0x7145bb, 0xd2baff)
        case .mint: return .shelf(0x006c5b, 0x86dbc6)
        case .system: return Color(nsColor: .controlAccentColor)
        }
    }

    var container: Color {
        switch self {
        case .ocean, .coast: return .shelf(0xbdcaff, 0x314887)
        case .iris: return .shelf(0xe9daff, 0x593987)
        case .mint: return .shelf(0xa8efdd, 0x075545)
        case .system: return primary.opacity(0.23)
        }
    }

    var panel: Color {
        switch self {
        case .iris: return .shelf(0xf6efff, 0x221e2b)
        case .mint: return .shelf(0xeaf6f1, 0x142523)
        case .system: return Color(nsColor: .windowBackgroundColor)
        default: return .shelf(0xf3f3fc, 0x191c27)
        }
    }

    var onPrimary: Color {
        self == .system ? Color(nsColor: .selectedMenuItemTextColor) : .shelf(0xffffff, 0x112449)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = ShelfTheme.ocean
}

extension EnvironmentValues {
    var shelfTheme: ShelfTheme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

struct ShelfSurface: ViewModifier {
    @AppStorage(ShelfTheme.key) private var theme = ShelfTheme.ocean
    var radius: CGFloat

    func body(content: Content) -> some View {
        content
            .environment(\.shelfTheme, theme)
            .tint(theme.primary)
            .accentColor(theme.primary)
            .background(theme.panel)
            .clipShape(MochiRectangle(radius: radius))
    }
}

struct MochiRowEntrance: ViewModifier {
    let index: Int
    let expanded: Bool
    let reduced: Bool

    func body(content: Content) -> some View {
        let shown = expanded || reduced
        let delay = 0.05 + 0.04 * Double(min(index, 4))
        content
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown ? 1 : 0.91)
            .offset(y: shown ? 0 : 25)
            .animation(reduced ? nil : MochiSpring.standard.animation.delay(delay), value: expanded)
    }
}

struct MochiPress {
    var offset: CGSize
    var scale: CGSize

    init(at point: CGPoint?, size: CGSize, follow: CGFloat = 2, depth: CGFloat = 0.94) {
        guard let point, size.width > 0, size.height > 0 else {
            offset = .zero
            scale = CGSize(width: 1, height: 1)
            return
        }
        let dx = follow * tanh((point.x - size.width / 2) / max(1, size.width / 2))
        let dy = follow * tanh((point.y - size.height / 2) / max(1, size.height / 2))
        offset = CGSize(width: dx, height: dy)
        scale = CGSize(width: depth * (1 + abs(dx) / size.width * 0.6), height: depth * (1 + abs(dy) / size.height * 0.6))
    }
}

final class MochiPressView: NSView {
    var itemID: UUID?
    var update: ((CGPoint?, CGSize) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        (window as? FloatingPanel)?.pressTargets.remove(self)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? FloatingPanel)?.pressTargets.add(self)
    }

    func press(_ point: CGPoint, dragging: Bool = false) -> Bool {
        let local = convert(point, from: nil)
        guard !isHiddenOrHasHiddenAncestor else { return false }
        if !dragging || itemID != nil {
            guard bounds.contains(local), visibleRect.contains(local) else { return false }
            if itemID == nil && !CGPath(roundedRect: bounds, cornerWidth: 22, cornerHeight: 22, transform: nil).contains(local) { return false }
        }
        update?(CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y), bounds.size)
        return true
    }

    func releasePress() { update?(nil, bounds.size) }
}

private struct MochiPressObserver: NSViewRepresentable {
    let id: UUID?
    let update: (CGPoint?, CGSize) -> Void

    func makeNSView(context: Context) -> MochiPressView {
        let view = MochiPressView()
        view.update = update
        view.itemID = id
        return view
    }

    func updateNSView(_ view: MochiPressView, context: Context) {
        view.itemID = id
        view.update = update
    }
}

struct MochiRowPress: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let id: UUID
    @Binding var pressed: Bool
    @State private var transform = MochiPress(at: nil, size: .zero)

    func body(content: Content) -> some View {
        content
            .scaleEffect(transform.scale)
            .animation(reduced ? nil : MochiSpring.press.animation, value: transform.scale)
            .offset(transform.offset)
            .animation(reduced ? nil : MochiSpring.follow.animation, value: transform.offset)
            .onDisappear {
                if transform.scale != CGSize(width: 1, height: 1) || transform.offset != .zero {
                    transform = MochiPress(at: nil, size: .zero)
                }
            }
            .background(MochiPressObserver(id: id) { point, size in
                pressed = point != nil
                transform = MochiPress(at: reduced ? nil : point, size: size)
            })
    }
}

struct MochiFilledButton: ButtonStyle {
    @Environment(\.shelfTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.onPrimary)
            .padding(.horizontal, 15)
            .frame(minHeight: 34)
            .background(theme.primary, in: MochiRectangle(radius: configuration.isPressed ? 12 : 20))
            .opacity(enabled ? 1 : 0.46)
            .scaleEffect(configuration.isPressed && !reduced ? 0.96 : 1)
            .animation(reduced ? nil : (configuration.isPressed ? MochiSpring.down : .release).animation, value: configuration.isPressed)
    }
}

struct MochiSwitch: ToggleStyle {
    @Environment(\.shelfTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack {
                MochiRectangle(radius: 12)
                    .fill(configuration.isOn ? theme.primary : DesignSystem.secondary)
                if !configuration.isOn {
                    MochiRectangle(radius: 10.5).fill(DesignSystem.field).padding(1.5)
                }
                Circle()
                    .fill(configuration.isOn ? theme.onPrimary : DesignSystem.secondary)
                    .frame(width: configuration.isOn ? 18 : 12, height: configuration.isOn ? 18 : 12)
                    .offset(x: configuration.isOn ? 7.5 : -7.5)
            }
            .frame(width: 39, height: 24)
            .animation(reduced ? nil : MochiSpring.control.animation, value: configuration.isOn)
        }
        .buttonStyle(ShelfButtonStyle())
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

struct CoastHeader: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [.shelf(0xaddfff, 0x272f60), .shelf(0xfff3d9, 0x454b75)], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.shelf(0xc0b7ff, 0x43295a), .shelf(0xffc894, 0x944f62)], startPoint: .top, endPoint: .bottom)
                .opacity(active ? 1 : 0)
            GeometryReader { proxy in
                Circle().fill(Color(shelfRGB: 0xffd169))
                    .frame(width: 34, height: 34)
                    .position(x: proxy.size.width - 114, y: active ? 52 : 25)
                Canvas { context, size in
                    let width = size.width
                    let height = size.height
                    func hill(_ x: CGFloat, _ y: CGFloat, _ base: CGFloat, _ color: Color) {
                        var path = Path()
                        path.move(to: CGPoint(x: x - base, y: height))
                        path.addLine(to: CGPoint(x: x, y: height - y))
                        path.addLine(to: CGPoint(x: x + base, y: height))
                        path.closeSubpath()
                        context.fill(path, with: .color(color))
                    }
                    hill(width - 157, 15, 72, .shelf(0x8ac8df, 0x555999))
                    hill(width - 85, 19, 52, .shelf(0x42bba3, 0x1b7067))
                    hill(width - 14, 27, 92, .shelf(0x2768ad, 0x192e56))
                    context.fill(Path(CGRect(x: 0, y: height - 5, width: width, height: 5)), with: .color(.shelf(0x338cea, 0x264879)))
                    for i in 0..<3 {
                        let cloud = CGRect(x: max(151, width - 185) + CGFloat(i) * 10, y: 8 + CGFloat(i % 2) * 4, width: 32, height: 5)
                        context.fill(Path(roundedRect: cloud, cornerRadius: 3), with: .color(.white.opacity(0.82)))
                    }
                }
            }
        }
        .animation(reduced ? nil : MochiSpring.slow.animation, value: active)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct MochiGlassFlex {
    var scale = CGSize(width: 1, height: 1)
    var drift = CGSize.zero

    init() {}

    init(width: CGFloat, down: CGPoint, finger: CGPoint) {
        let length = max(width, 160)
        let lift = 1 + 16 / length
        func amount(_ delta: CGFloat, _ inside: CGFloat) -> CGFloat {
            let raw = max(0, delta * delta - inside * inside) / 6000 + inside * inside / 24000
            let t = raw / 0.02
            if t <= 2 { return 0.02 * tanh(t) }
            let shoulder = tanh(CGFloat(2))
            return 0.02 * (shoulder - (1 - shoulder * shoulder) * 2 * expm1(-(t - 2) / 2))
        }
        let dx = finger.x - down.x
        let dy = finger.y - down.y
        let ex = amount(dx, min(width, max(0, finger.x)) - down.x)
        let ey = amount(dy, min(44, max(0, finger.y)) - down.y)
        scale = CGSize(width: lift + ex - ey, height: lift - ex + ey)
        drift = CGSize(width: ex * (dx < 0 ? -44 : 44), height: ey * (dy < 0 ? -44 : 44))
    }
}

struct MochiFloatingToolbar: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shelfTheme) private var theme
    @State private var down: CGPoint?
    @State private var flex = MochiGlassFlex()
    @State private var glow: CGFloat?
    var interactive = true

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let shape = Capsule(style: .continuous)
        content
            .background {
                ZStack {
                    if !opaque { shape.fill(.ultraThinMaterial) }
                    shape.fill(theme.panel.opacity(opaque ? 1 : dark ? 0.18 : 0.16))
                    shape.fill(Color.white.opacity(dark ? 0.065 : 0.24))
                    if let glow {
                        shape.fill(RadialGradient(colors: [Color.white.opacity(0.21), .clear],
                                                  center: UnitPoint(x: glow, y: 0.5), startRadius: 0, endRadius: 52))
                    }
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.29 : 0.9),
                                                              .white.opacity(dark ? 0.06 : 0.18),
                                                              .white.opacity(dark ? 0.14 : 0.53)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
                }
                .contentShape(shape)
                .onTapGesture {}
                .shadow(color: .black.opacity(dark ? 0.18 : 0.065), radius: 8, y: 3)
            }
            .scaleEffect(reduced ? CGSize(width: 1, height: 1) : flex.scale)
            .offset(reduced ? .zero : flex.drift)
            .background {
                if interactive {
                    MochiPressObserver(id: nil) { point, size in
                        let spring = point == nil ? MochiSpring(response: 0.36, ratio: 0.6) : MochiSpring(response: 0.314, ratio: 0.625)
                        withAnimation(reduced ? nil : spring.animation) {
                            if let point {
                                let origin = down ?? point
                                down = origin
                                glow = point.x / max(1, size.width)
                                flex = MochiGlassFlex(width: size.width, down: origin, finger: point)
                            } else {
                                down = nil
                                glow = nil
                                flex = MochiGlassFlex()
                            }
                        }
                    }
                }
            }
    }
}

extension MochiSpring {
    static let pop = MochiSpring(response: 0.36, ratio: 0.78)
    static let settle = MochiSpring(response: 0.28, ratio: 1)

    func advance(position: Double, velocity: Double, target: Double, by time: Double) -> (Double, Double) {
        let decay = damping / 2
        let speed = sqrt(max(0, stiffness - decay * decay))
        let sine = speed == 0 ? time : sin(speed * time) / speed
        let cosine = cos(speed * time)
        let envelope = exp(-decay * time)
        let offset = position - target
        let x = offset * cosine + (velocity + decay * offset) * sine
        let v = velocity * cosine - (decay * velocity + stiffness * offset) * sine
        return (target + envelope * x, envelope * v)
    }
}

struct MochiDialogMotion {
    private(set) var progress = 0.0
    private(set) var velocity = 0.0
    private(set) var closing = false
    private var start = 0.0
    private var startScale = 1.12
    private var startAlpha = 0.0

    var scale: Double {
        if closing {
            guard start >= 0.0001 else { return 0.94 }
            return startScale + (0.94 - startScale) * max(0, (start - progress) / start)
        }
        if start > 1.0001 {
            return 1 + (startScale - 1) * min(1, max(0, (progress - 1) / (start - 1)))
        }
        if progress > 1 { return 1 - 0.12 * (progress - 1) }
        guard start < 0.999 else { return startScale }
        return startScale + (1 - startScale) * max(0, (progress - start) / (1 - start))
    }

    var alpha: Double {
        func smoothstep(_ low: Double, _ high: Double) -> Double {
            let t = min(1, max(0, (progress - low) / (high - low)))
            return t * t * (3 - 2 * t)
        }
        if closing {
            guard start > 0.0001 else { return 0 }
            return startAlpha * smoothstep(max(0, start - 0.72), start)
        }
        if 1 - start <= 0.0001 { return progress > start ? 1 : startAlpha }
        return startAlpha + (1 - startAlpha) * smoothstep(start, min(1, start + 0.65))
    }

    mutating func reverse() {
        let current = (scale, alpha)
        closing.toggle()
        start = max(0, progress)
        startScale = start > 0 ? current.0 : closing ? 0.94 : 1.12
        startAlpha = start > 0 ? current.1 : 0
    }

    mutating func advance(by time: Double, reduced: Bool = false) -> Bool {
        let target = closing ? 0.0 : 1.0
        let spring = closing ? MochiSpring.settle : .pop
        (progress, velocity) = spring.advance(position: progress, velocity: velocity, target: target, by: time)
        guard reduced || (closing && alpha == 0 && velocity <= 0) ||
                (abs(progress - target) < 0.0005 && abs(velocity) < 0.02) else { return false }
        progress = target
        velocity = 0
        return true
    }
}
