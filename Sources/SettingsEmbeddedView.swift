import SwiftUI

struct SettingsEmbeddedView: View {
    @ObservedObject var clipboardManager: ClipboardManager
    @ObservedObject var snippetManager: SnippetManager
    var onBack: () -> Void

    @ObservedObject private var lang = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sectionAnimation
    @State private var forward = true
    @AppStorage("settings.section") private var section = 0

    private let sectionKeys = ["settings.tab.general", "settings.tab.rules", "settings.tab.data", "settings.tab.about"]

    private let sectionIcons = ["slider.horizontal.3", "wand.and.stars", "externaldrive", "info.circle"]

    var body: some View {
        VStack(spacing: 0) {
            Text(lang.l("settings.title"))
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 38)
                .overlay(alignment: .trailing) {
                    Button(action: onBack) {
                        Label(lang.l("button.back"), systemImage: "chevron.left")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                    }
                    .buttonStyle(ShelfButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .padding(.trailing, 10)
                }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(sectionKeys.indices, id: \.self) { i in
                        ShelfTab(
                            title: lang.l(sectionKeys[i]), icon: sectionIcons[i], selected: section == i,
                            namespace: sectionAnimation, compact: proxy.size.width < 320
                        ) {
                            guard section != i else { return }
                            forward = i > section
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                section = i
                            }
                        }
                    }
                }
            }
            .frame(height: 29)
            .padding(.horizontal, 12)
            .padding(.bottom, 9)
            Divider().opacity(0.6)
            ScrollView {
                SettingsView(clipboardManager: clipboardManager, snippetManager: snippetManager, section: section)
                    .accessibilityIdentifier("settingsView")
            }
            .id(section)
            .transition(contentTransition)
        }
        .clipped()
        .transition(.opacity)
    }

    private var contentTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        let offset: CGFloat = forward ? 14 : -14
        return .asymmetric(
            insertion: .offset(x: offset).combined(with: .opacity),
            removal: .offset(x: -offset).combined(with: .opacity)
        )
    }
}

struct SettingsSectionStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 16) {
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct SettingsRow<Control: View>: View {
    let label: String
    var icon: String? = nil
    var caption: String? = nil
    var controlWidth: CGFloat? = nil
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 9) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: DesignSystem.FontSize.body))
                if let caption {
                    Text(caption)
                        .font(.system(size: DesignSystem.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DesignSystem.Spacing.lg)
            control()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(label)
                .fixedSize()
                .frame(width: controlWidth, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 40)
    }
}

struct SettingsCard<Content: View>: View {
    let title: String?
    var icon: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                HStack(spacing: 6) {
                    if let icon {
                        Image(systemName: icon)
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(title)
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity)
            .shelfSurface()
        }
    }
}
