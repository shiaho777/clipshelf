import SwiftUI

struct LanguagePickerView: View {
    var title: String? = nil
    var subtitle: String? = nil
    var showsCurrentSelection: Bool = false
    var onSelected: ((String) -> Void)? = nil

    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        VStack(spacing: 20) {
            if title == nil && !showsCurrentSelection {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 78, height: 78)
                    .accessibilityHidden(true)
                Text(lang.l("language.choose.title"))
                    .font(.system(size: 19, weight: .semibold))
            }
            if let title {
                VStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .multilineTextAlignment(.center)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
            }

            VStack(spacing: 10) {
                ForEach(AppLanguageOption.all) { option in
                    languageButton(option)
                }
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func languageButton(_ option: AppLanguageOption) -> some View {
        let selected = showsCurrentSelection && lang.language == option.code
        return Button {
            lang.selectLanguage(option.code)
            onSelected?(option.code)
        } label: {
            HStack(spacing: 14) {
                Text(option.flag)
                    .font(.system(size: 28))
                    .frame(width: 36, height: 36)
                Text(option.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 16, weight: .semibold))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(
                MochiRectangle(radius: 20)
                    .fill(selected ? Color.accentColor.opacity(0.16) : DesignSystem.card)
            )
            .overlay(
                MochiRectangle(radius: 20)
                    .stroke(selected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(MochiRectangle(radius: 20))
        }
        .buttonStyle(ShelfButtonStyle())
    }
}

struct LanguageSwitcherButton: View {
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        Menu {
            Picker(lang.l("language.switch"), selection: Binding(
                get: { lang.language },
                set: { lang.selectLanguage($0) }
            )) {
                ForEach(AppLanguageOption.all) { option in
                    Text(option.title).tag(option.code)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "globe")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(lang.l("language.switch"))
        .accessibilityLabel(lang.l("language.switch"))
    }
}
