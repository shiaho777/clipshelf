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
                Image(systemName: "globe")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(Color.accentColor)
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
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(selected ? 0.10 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
