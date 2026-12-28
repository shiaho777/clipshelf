import SwiftUI
import AppKit

enum WindowLayout {
    static let mainPanelSize = CGSize(width: 340, height: 480)
    static let popupSize = CGSize(width: 360, height: 440)
    static let previewSize = CGSize(width: 400, height: 380)
    static let editorSize = CGSize(width: 380, height: 400)
}

enum PopupPlacement {
    static func screenFrame(for parentFrame: CGRect) -> CGRect {
        let center = NSPoint(x: parentFrame.midX, y: parentFrame.midY)
        let containing = NSScreen.screens.first { $0.frame.contains(center) }
        return (containing ?? NSScreen.main)?.visibleFrame ?? .zero
    }

    static func clamp(origin: NSPoint, size: CGSize, within screenFrame: CGRect) -> NSPoint {
        guard screenFrame != .zero else { return origin }
        var x = origin.x
        var y = origin.y
        if x + size.width > screenFrame.maxX { x = screenFrame.maxX - size.width }
        if x < screenFrame.minX { x = screenFrame.minX }
        if y + size.height > screenFrame.maxY { y = screenFrame.maxY - size.height }
        if y < screenFrame.minY { y = screenFrame.minY }
        return NSPoint(x: x, y: y)
    }

    static func origin(parentFrame: CGRect, size: CGSize) -> NSPoint {
        let screen = screenFrame(for: parentFrame)
        var candidate = NSPoint(
            x: parentFrame.minX + 28,
            y: parentFrame.maxY - size.height - 28
        )
        if screen != .zero {
            let leftX = parentFrame.minX - size.width - 12
            let rightX = parentFrame.maxX + 12
            if leftX >= screen.minX {
                candidate = NSPoint(x: leftX, y: parentFrame.maxY - size.height)
            } else if rightX + size.width <= screen.maxX {
                candidate = NSPoint(x: rightX, y: parentFrame.maxY - size.height)
            }
        }
        return clamp(origin: candidate, size: size, within: screen)
    }
}

private final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
              let editor = firstResponder as? NSTextView, editor.isEditable, !editor.hasMarkedText() else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v": editor.pasteAsPlainText(nil)
        case "a": editor.selectAll(nil)
        case "x": editor.cut(nil)
        case "c": editor.copy(nil)
        default: return false
        }
        return true
    }
}

enum PopupPresentation {
    @MainActor
    static var hasVisiblePopup: Bool {
        NSApp.windows.contains { $0 is PopupPanel && $0.isVisible }
    }

    static func present(_ panel: NSPanel) {
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel.animateClipboardContent(appearing: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ShelfMotion.open
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    static func dismiss(_ panel: NSPanel) {
        guard panel.isVisible else {
            panel.close()
            return
        }
        panel.animateClipboardContent(appearing: false)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = ShelfMotion.close
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.close()
            panel.alphaValue = 1
        })
    }
}

private struct PopupWindowDismissKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var popupWindowDismiss: () -> Void {
        get { self[PopupWindowDismissKey.self] }
        set { self[PopupWindowDismissKey.self] = newValue }
    }
}

private struct WindowConfigurator: NSViewRepresentable {
    let configure: (NSWindow) -> Void

    final class Coordinator {
        var didConfigure = false
        var pendingWorkItem: DispatchWorkItem?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        scheduleConfigure(view: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        scheduleConfigure(view: nsView, context: context)
    }

    private func scheduleConfigure(view: NSView, context: Context) {
        guard !context.coordinator.didConfigure else { return }
        let coordinator = context.coordinator
        coordinator.pendingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak coordinator, weak view] in
            guard let coordinator, !coordinator.didConfigure else { return }
            coordinator.pendingWorkItem = nil
            guard let window = view?.window else { return }
            coordinator.didConfigure = true
            configure(window)
        }
        coordinator.pendingWorkItem = work
        DispatchQueue.main.async(execute: work)
    }
}

private struct BoolPopupWindowPresenter<PopupContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let size: CGSize
    let content: () -> PopupContent

    final class Coordinator: NSObject, NSWindowDelegate {
        var isPresented: Binding<Bool>
        let size: CGSize
        let content: () -> PopupContent
        weak var anchorView: NSView?
        var window: PopupPanel?
        var isClosingProgrammatically = false

        init(isPresented: Binding<Bool>, size: CGSize, content: @escaping () -> PopupContent) {
            self.isPresented = isPresented
            self.size = size
            self.content = content
        }

        func updateWindow() {
            guard isPresented.wrappedValue else {
                closeWindow()
                return
            }

            let rootView = AnyView(
                content()
                    .environment(\.popupWindowDismiss) { [weak self] in
                        self?.closeWindow()
                    }
            )

            if let window {
                (window.contentViewController as? NSHostingController<AnyView>)?.rootView = rootView
                if !window.isVisible {
                    window.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                return
            }

            let panel = PopupPanel(
                contentRect: NSRect(origin: .zero, size: NSSize(width: size.width, height: size.height)),
                styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.minSize = NSSize(width: size.width, height: size.height)
            panel.maxSize = NSSize(width: size.width, height: size.height)
            panel.delegate = self
            panel.isReleasedWhenClosed = false
            panel.hasShadow = true
            panel.backgroundColor = .windowBackgroundColor
            panel.isOpaque = true
            let controller = NSHostingController(rootView: rootView)
            controller.sizingOptions = []
            panel.contentViewController = controller
            panel.setFrame(NSRect(origin: panel.frame.origin, size: size), display: false)

            if let parentWindow = anchorView?.window {
                let frame = parentWindow.frame
                panel.setFrameOrigin(PopupPlacement.origin(parentFrame: frame, size: size))
                panel.level = parentWindow.level.rawValue >= NSWindow.Level.floating.rawValue
                    ? parentWindow.level + 1
                    : .floating
            } else {
                panel.center()
                panel.level = .floating
            }

            window = panel
            PopupPresentation.present(panel)
        }

        func closeWindow() {
            guard let window else { return }
            isClosingProgrammatically = true
            PopupPresentation.dismiss(window)
        }

        func windowWillClose(_ notification: Notification) {
            window = nil
            let shouldResetBinding = isPresented.wrappedValue
            let programmatic = isClosingProgrammatically
            isClosingProgrammatically = false
            if shouldResetBinding {
                DispatchQueue.main.async {
                    self.isPresented.wrappedValue = false
                }
            } else if programmatic {
                DispatchQueue.main.async {
                    self.isPresented.wrappedValue = false
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented, size: size, content: content)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.anchorView = nsView
        context.coordinator.isPresented = $isPresented
        context.coordinator.updateWindow()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.closeWindow()
    }
}

private struct ItemPopupWindowPresenter<Item: Identifiable, PopupContent: View>: NSViewRepresentable {
    @Binding var item: Item?
    let size: CGSize
    let content: (Item) -> PopupContent

    final class Coordinator: NSObject, NSWindowDelegate {
        var item: Binding<Item?>
        let size: CGSize
        let content: (Item) -> PopupContent
        weak var anchorView: NSView?
        var window: PopupPanel?
        var presentedItemID: Item.ID?

        init(item: Binding<Item?>, size: CGSize, content: @escaping (Item) -> PopupContent) {
            self.item = item
            self.size = size
            self.content = content
        }

        func updateWindow() {
            guard let itemValue = item.wrappedValue else {
                closeWindow()
                return
            }

            let rootView = AnyView(
                content(itemValue)
                    .environment(\.popupWindowDismiss) { [weak self] in
                        self?.closeWindow()
                    }
            )

            if let window {
                presentedItemID = itemValue.id
                (window.contentViewController as? NSHostingController<AnyView>)?.rootView = rootView
                if !window.isVisible {
                    window.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                return
            }

            let panel = PopupPanel(
                contentRect: NSRect(origin: .zero, size: NSSize(width: size.width, height: size.height)),
                styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.minSize = NSSize(width: size.width, height: size.height)
            panel.maxSize = NSSize(width: size.width, height: size.height)
            panel.delegate = self
            panel.isReleasedWhenClosed = false
            panel.hasShadow = true
            panel.backgroundColor = .windowBackgroundColor
            panel.isOpaque = true
            let controller = NSHostingController(rootView: rootView)
            controller.sizingOptions = []
            panel.contentViewController = controller
            panel.setFrame(NSRect(origin: panel.frame.origin, size: size), display: false)

            if let parentWindow = anchorView?.window {
                let frame = parentWindow.frame
                panel.setFrameOrigin(PopupPlacement.origin(parentFrame: frame, size: size))
                panel.level = parentWindow.level.rawValue >= NSWindow.Level.floating.rawValue
                    ? parentWindow.level + 1
                    : .floating
            } else {
                panel.center()
                panel.level = .floating
            }

            presentedItemID = itemValue.id
            window = panel
            PopupPresentation.present(panel)
        }

        func closeWindow() {
            guard let window else { return }
            PopupPresentation.dismiss(window)
        }

        func windowWillClose(_ notification: Notification) {
            window = nil
            presentedItemID = nil
            if item.wrappedValue != nil {
                DispatchQueue.main.async {
                    self.item.wrappedValue = nil
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(item: $item, size: size, content: content)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.anchorView = nsView
        context.coordinator.item = $item
        context.coordinator.updateWindow()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.closeWindow()
    }
}

extension View {
    func standardPopupLayout(size: CGSize = WindowLayout.popupSize) -> some View {
        self
            .frame(width: size.width, height: size.height)
            .background(DesignSystem.panel)
            .ignoresSafeArea(.container, edges: .top)
            .background(
                WindowConfigurator { window in
                    window.isMovableByWindowBackground = true
                    window.minSize = NSSize(width: size.width, height: size.height)
                    window.maxSize = NSSize(width: size.width, height: size.height)
                }
            )
    }

    func popupWindow<PopupContent: View>(
        isPresented: Binding<Bool>,
        size: CGSize = WindowLayout.popupSize,
        @ViewBuilder content: @escaping () -> PopupContent
    ) -> some View {
        background(BoolPopupWindowPresenter(isPresented: isPresented, size: size, content: content))
    }

    func popupWindow<Item: Identifiable, PopupContent: View>(
        item: Binding<Item?>,
        size: CGSize = WindowLayout.popupSize,
        @ViewBuilder content: @escaping (Item) -> PopupContent
    ) -> some View {
        background(ItemPopupWindowPresenter(item: item, size: size, content: content))
    }

    func standardEditorSurface(cornerRadius: CGFloat = DesignSystem.Radius.editor) -> some View {
        self
            .scrollContentBackground(.hidden)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .shelfSurface(radius: cornerRadius)
    }
}

enum DesignSystem {
    static let panel = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.13, green: 0.14, blue: 0.17, alpha: 1)
        }
        return NSColor(srgbRed: 0.953, green: 0.96, blue: 0.977, alpha: 1)
    })

    enum Radius {
        static let badge: CGFloat = 5
        static let control: CGFloat = 8
        static let card: CGFloat = 11
        static let editor: CGFloat = 12
    }

    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
        static let xl: CGFloat = 16
        static let xxl: CGFloat = 20
    }

    enum FontSize {
        static let sheetTitle: CGFloat = 15
        static let body: CGFloat = 13
        static let secondary: CGFloat = 12
        static let caption: CGFloat = 11
        static let footnote: CGFloat = 10
    }

    enum Header {
        static let horizontalPadding: CGFloat = 20
        static let verticalPadding: CGFloat = 10
        static let closeIconSize: CGFloat = 12
        static let actionIconSize: CGFloat = 14
    }

    enum Footer {
        static let horizontalPadding: CGFloat = 20
        static let verticalPadding: CGFloat = 12
    }
}

struct ShelfButtonStyle: ButtonStyle {
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(configuration.isPressed ? 0.13 : hovered ? 0.075 : 0))
            }
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .onHover { hovered = $0 }
    }
}

struct ShelfTab: View {
    let title: String
    let icon: String
    let selected: Bool
    let namespace: Namespace.ID
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if !compact {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 29)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .matchedGeometryEffect(id: "selection", in: namespace)
                }
            }
        }
        .buttonStyle(ShelfButtonStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ShelfKey: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(minWidth: 19, minHeight: 19)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(.secondary)
    }
}

extension View {
    func shelfSurface(radius: CGFloat = DesignSystem.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color(NSColor.controlBackgroundColor).opacity(0.62), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 1).allowsHitTesting(false))
    }
}

struct SheetHeader<Trailing: View>: View {
    let title: String
    var onClose: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        onClose: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.onClose = onClose
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignSystem.Spacing.md) {
                Text(title)
                    .font(.system(size: DesignSystem.FontSize.sheetTitle, weight: .semibold))
                Spacer()
                trailing()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: DesignSystem.Header.closeIconSize, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(ShelfButtonStyle())
                    .help(LanguageManager.shared.l("button.cancel"))
                    .accessibilityLabel(LanguageManager.shared.l("button.cancel"))
                }
            }
            .padding(.horizontal, DesignSystem.Header.horizontalPadding)
            .padding(.vertical, DesignSystem.Header.verticalPadding)

            Divider().opacity(0.6)
        }
    }
}

struct SheetHeaderIconButton: View {
    let icon: String
    var help: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: DesignSystem.Header.actionIconSize))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(ShelfButtonStyle())
        .help(help ?? "")
        .accessibilityLabel(help ?? "")
    }
}

struct SheetFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.6)
            HStack(spacing: DesignSystem.Spacing.lg) {
                content()
            }
            .padding(.horizontal, DesignSystem.Footer.horizontalPadding)
            .controlSize(.regular)
            .padding(.vertical, DesignSystem.Footer.verticalPadding)
            .background(Color.primary.opacity(0.025))
        }
    }
}

struct SearchField: View {
    enum Size {
        case regular
        case compact

        var iconSize: CGFloat {
            switch self {
            case .regular: return 14
            case .compact: return 12
            }
        }
        var fontSize: CGFloat {
            switch self {
            case .regular: return 14
            case .compact: return 13
            }
        }
        var horizontalPadding: CGFloat {
            switch self {
            case .regular: return DesignSystem.Spacing.xl
            case .compact: return DesignSystem.Spacing.lg
            }
        }
        var height: CGFloat {
            self == .regular ? 40 : 34
        }
    }

    @Binding var text: String
    @ObservedObject private var lang = LanguageManager.shared
    var placeholder: String? = nil
    var size: Size = .regular
    var reduceMotion: Bool = false
    var focus: FocusState<Bool>.Binding?
    @State private var isHovered = false

    @FocusState private var localFocus: Bool
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var isFocused: Bool {
        focus?.wrappedValue ?? localFocus
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: size.iconSize, weight: .medium))
                .foregroundStyle(isFocused ? Color.accentColor : Color.secondary)
            TextField(placeholder ?? lang.l("search.placeholder"), text: $text)
                .focused(focus ?? $localFocus)
                .textFieldStyle(.plain)
                .font(.system(size: size.fontSize))
            if !text.isEmpty {
                Button {
                    text = ""
                    (focus ?? $localFocus).wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: size.iconSize))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(lang.l("search.clearSearch"))
            }
        }
        .padding(.horizontal, size.horizontalPadding)
        .frame(height: size.height)
        .shelfSurface(radius: DesignSystem.Radius.editor)
        .overlay {
            RoundedRectangle(cornerRadius: DesignSystem.Radius.editor, style: .continuous)
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.72) : Color.primary.opacity(isHovered ? 0.15 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { (focus ?? $localFocus).wrappedValue = true }
        .padding(.horizontal, size == .regular ? DesignSystem.Spacing.lg : DesignSystem.Spacing.md)
        .padding(.vertical, size == .regular ? 4 : 7)
        .onHover { isHovered = $0 }
        .animation(reduceMotion || systemReduceMotion ? nil : .easeOut(duration: 0.15), value: isFocused)
        .animation(reduceMotion || systemReduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
    }
}

struct TagBadge: View {
    let text: String
    var systemImage: String?
    var color: Color = .blue
    var fontSize: CGFloat = 10

    init(_ text: String, systemImage: String? = nil, color: Color = .blue, fontSize: CGFloat = 10) {
        self.text = text
        self.systemImage = systemImage
        self.color = color
        self.fontSize = fontSize
    }

    var body: some View {
        HStack(spacing: 2) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: fontSize))
            }
            Text(text)
                .lineLimit(1)
                .font(.system(size: fontSize, weight: .medium, design: .rounded))
        }
        .padding(.horizontal, DesignSystem.Spacing.sm)
        .padding(.vertical, 2)
        .background(color.opacity(0.14))
        .foregroundColor(color.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.badge + 1, style: .continuous))
    }
}

struct EmptyStateView: View {
    let icon: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xl - 2) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 58, height: 58)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Text(message)
                .font(.system(size: DesignSystem.FontSize.body, weight: .medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: DesignSystem.FontSize.secondary, weight: .medium))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
