import SwiftUI
import AppKit

struct SettingsView: View {
    @ObservedObject var clipboardManager: ClipboardManager
    let section: Int

    var body: some View {
        switch section {
        case 0:
            SettingsGeneralSectionPanel(clipboardManager: clipboardManager)
        case 1:
            SettingsRulesSectionPanel(clipboardManager: clipboardManager)
        case 2:
            SettingsDataSectionPanel(clipboardManager: clipboardManager)
        default:
            SettingsAboutSectionPanel(clipboardManager: clipboardManager)
        }
    }
}

struct SettingsGeneralSectionPanel: View {
    @ObservedObject var clipboardManager: ClipboardManager
    @ObservedObject private var lang = LanguageManager.shared
    @ObservedObject private var hotKeyManager = HotKeyManager.shared
    @StateObject private var settingsVM = SettingsViewModel()

    @AppStorage(ShelfTheme.key) private var theme = ShelfTheme.ocean
    private let historyLimits = [500, 1000, 10_000, 50_000, 100_000, 0]
    private let hotWindowLimits = [500, 1_000, 2_000, 5_000, 10_000]
    private let cleanupOptions: [(key: String, value: Int)] = [
        ("settings.cleanup.never", 0),
        ("settings.cleanup.1day", 1),
        ("settings.cleanup.3days", 3),
        ("settings.cleanup.7days", 7),
        ("settings.cleanup.30days", 30)
    ]

    var body: some View {
        SettingsSectionStack {
            SettingsCard(title: nil) {
                SettingsRow(label: lang.l("settings.launchAtLogin"), icon: "power") {
                    Toggle("", isOn: $settingsVM.launchAtLogin)
                        .labelsHidden()
                        .onChange(of: settingsVM.launchAtLogin) { _ in
                            settingsVM.handleLaunchAtLoginToggleChange()
                        }
                }
                if let errorKey = settingsVM.launchAtLoginErrorKey {
                    Text(lang.l(errorKey))
                        .font(.system(size: DesignSystem.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                }
                SettingsRow(label: lang.l("settings.language"), icon: "globe") {
                    Picker("", selection: Binding(
                        get: { lang.language },
                        set: { lang.selectLanguage($0) }
                    )) {
                        ForEach(AppLanguageOption.all) { option in
                            Text(option.title).tag(option.code)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                HotKeyRecorderView(hotKey: $hotKeyManager.mainHotKey)
                AutoPasteControl(inSettings: true)
            }
            .onAppear {
                settingsVM.loadLaunchAtLoginPreferenceIfNeeded()
            }
            SettingsCard(title: lang.l("theme.title"), icon: "paintpalette") {
                HStack(spacing: 6) {
                    ForEach(ShelfTheme.allCases, id: \.self) { option in
                        Button {
                            theme = option
                        } label: {
                            VStack(spacing: 5) {
                                ZStack {
                                    Circle().fill(option.primary).frame(width: 33, height: 33)
                                    if option == .coast {
                                        Image(systemName: "sun.horizon.fill").foregroundStyle(.yellow)
                                    } else if option == .system {
                                        Image(systemName: "macwindow").foregroundStyle(option.onPrimary)
                                    }
                                    if option == theme {
                                        Circle().strokeBorder(option.primary, lineWidth: 2).frame(width: 41, height: 41)
                                    }
                                }
                                .frame(height: 42)
                                Text(lang.l("theme." + option.rawValue))
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(ShelfButtonStyle())
                        .accessibilityAddTraits(option == theme ? .isSelected : [])
                    }
                }
                .padding(12)
            }
            SettingsCard(title: lang.l("settings.history.section"), icon: "clock.arrow.circlepath") {
                SettingsRow(label: lang.l("settings.maxHistory"), controlWidth: pickerWidth) {
                    Picker("", selection: $clipboardManager.maxHistoryCount) {
                        ForEach(historyLimits, id: \.self) { limit in
                            Text(limit == 0 ? lang.l("settings.maxHistory.unlimited") : "\(limit)").tag(limit)
                        }
                    }
                    .labelsHidden()
                }
                SettingsRow(label: lang.l("settings.hotWindow"),
                            caption: lang.l("settings.hotWindow.description"),
                            controlWidth: pickerWidth) {
                    Picker("", selection: $clipboardManager.hotWindowCount) {
                        ForEach(hotWindowLimits, id: \.self) { limit in
                            Text("\(limit)").tag(limit)
                        }
                    }
                    .labelsHidden()
                }
                SettingsRow(label: lang.l("settings.autoCleanup"), controlWidth: pickerWidth) {
                    Picker("", selection: $clipboardManager.autoCleanupInterval) {
                        ForEach(cleanupOptions, id: \.value) { option in
                            Text(lang.l(option.key)).tag(option.value)
                        }
                    }
                    .labelsHidden()
                }
                SettingsRow(label: lang.l("settings.smartPaste"),
                            caption: lang.l("settings.smartPaste.description")) {
                    Toggle("", isOn: $clipboardManager.smartPasteEnabled)
                        .labelsHidden()
                }
            }
        }
    }

    private var pickerWidth: CGFloat { 110 }
}

struct SettingsRulesSectionPanel: View {
    @ObservedObject var clipboardManager: ClipboardManager

    var body: some View {
        SettingsSectionStack {
            RulesSettingsView(clipboardManager: clipboardManager)
        }
    }
}

struct SettingsDataSectionPanel: View {
    @ObservedObject var clipboardManager: ClipboardManager
    @ObservedObject private var lang = LanguageManager.shared
    @State private var showExportSuccess = false
    @State private var showImportSuccess = false
    @State private var importExportError: String?
    @AppStorage("settings.exportFormat") private var exportFormat = 3

    var body: some View {
        SettingsSectionStack {
            SettingsCard(title: lang.l("settings.export"), icon: "square.and.arrow.up") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lang.l("settings.exportFormat"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $exportFormat) {
                        Text(lang.l("settings.exportFormat.compact")).tag(3)
                        Text(lang.l("settings.exportFormat.zip")).tag(0)
                        Text(lang.l("settings.exportFormat.csv")).tag(1)
                        Text(lang.l("settings.exportFormat.md")).tag(2)
                    }
                    .labelsHidden()
                }
                .padding(14)
                Divider().padding(.horizontal, 14)
                transferButton(lang.l("settings.export")) { exportData() }
                    .disabled(clipboardManager.isTransferringHistory)
                if clipboardManager.isExporting { ProgressView().controlSize(.small) }
                if showExportSuccess {
                    captionText(lang.l("settings.exportSuccess"))
                }
                if let error = importExportError {
                    captionText(error)
                }
            }
            SettingsCard(title: lang.l("settings.import"), icon: "square.and.arrow.down") {
                transferButton(lang.l("settings.import")) { importData() }
                    .disabled(clipboardManager.isTransferringHistory)
                transferButton(lang.l("settings.importMaccy")) { importFromMaccy() }
                    .disabled(clipboardManager.isTransferringHistory)
                transferButton(lang.l("settings.importAlfred")) { importFromAlfred() }
                    .disabled(clipboardManager.isTransferringHistory)
                if clipboardManager.isImporting { ProgressView().controlSize(.small) }
                if showImportSuccess {
                    captionText(lang.l("settings.importSuccess"))
                }
            }
        }
    }

    private func transferButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
        }
        .buttonStyle(ShelfButtonStyle())
    }

    private func captionText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: DesignSystem.FontSize.caption))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func exportData() {
        let format = HistoryExportFormat(rawValue: exportFormat) ?? .compact
        guard let url = format.chooseDestination() else { return }
        showExportSuccess = false
        importExportError = nil
        Task { @MainActor in
            do {
                try await clipboardManager.exportHistory(format, to: url)
                showExportSuccess = true
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                showExportSuccess = false
            } catch {
                importExportError = error.localizedDescription
            }
        }
    }

    private func startImport(_ source: HistoryImportSource, from url: URL) {
        showImportSuccess = false
        importExportError = nil
        Task { @MainActor in
            do {
                try await clipboardManager.importHistory(source, from: url)
                showImportSuccess = true
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                showImportSuccess = false
            } catch {
                importExportError = error.localizedDescription
            }
        }
    }

    private func importFromMaccy() {
        let panel = NSOpenPanel()
        panel.title = lang.l("settings.importMaccy.panelTitle")
        panel.message = lang.l("settings.importMaccy.panelMessage")
        panel.allowedContentTypes = [.init(filenameExtension: "sqlite") ?? .data]
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startImport(.maccy, from: url)
    }

    private func importFromAlfred() {
        let panel = NSOpenPanel()
        panel.title = lang.l("settings.importAlfred.panelTitle")
        panel.message = lang.l("settings.importAlfred.panelMessage")
        panel.allowedContentTypes = [.init(filenameExtension: "alfdb") ?? .data]
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startImport(.alfred, from: url)
    }

    private func importData() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "csb") ?? .data, .init(filenameExtension: "clipbackup") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startImport(.backup, from: url)
    }
}

struct SettingsAboutSectionPanel: View {
    @ObservedObject var clipboardManager: ClipboardManager
    @ObservedObject private var lang = LanguageManager.shared
    @State private var showClearConfirm = false

    var body: some View {
        SettingsSectionStack {
            SettingsCard(title: nil) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(lang.l("app.title"))
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                        Text(lang.l("settings.version") + " " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                Divider().padding(.horizontal, 14)
                LabeledContent(lang.l("about.platform"), value: lang.l("about.platformValue"))
                    .font(.system(size: 12))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                SettingsRow(label: lang.l("about.itemsStored")) {
                    Text("\(clipboardManager.totalStoredCount)")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
            SettingsCard(title: lang.l("update.section"), icon: "arrow.down.circle") {
                UpdateSectionView()
            }
            SettingsCard(title: lang.l("about.links"), icon: "link") {
                aboutLink(key: "about.starGitHub", url: "https://github.com/shiaho777/clipshelf")
                aboutLink(key: "about.changelog", url: "https://github.com/shiaho777/clipshelf/blob/main/CHANGELOG.md")
                aboutLink(key: "about.contributing", url: "https://github.com/shiaho777/clipshelf/blob/main/CONTRIBUTING.md")
                aboutLink(key: "about.reportBug", url: "https://github.com/shiaho777/clipshelf/issues/new?template=bug_report.md")
            }
            SettingsCard(title: nil) {
                Button {
                    showClearConfirm = true
                } label: {
                    Text(lang.l("settings.clearAll"))
                        .font(.system(size: DesignSystem.FontSize.secondary, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(ShelfButtonStyle())
                .foregroundColor(.red)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                        .fill(Color.red.opacity(0.08))
                )
                .alert(lang.l("settings.clearAllConfirm"), isPresented: $showClearConfirm) {
                    Button(lang.l("button.cancel"), role: .cancel) {}
                    Button(lang.l("button.clear"), role: .destructive) {
                        clipboardManager.clearAll()
                    }
                }
            }
        }
    }

    private func aboutLink(key: String, url: String) -> some View {
        Button {
            NSWorkspace.shared.open(URL(string: url)!)
        } label: {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Text(lang.l(key))
                    .font(.system(size: DesignSystem.FontSize.secondary))
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .foregroundColor(.accentColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .buttonStyle(ShelfButtonStyle())
    }
}

struct AutoPasteControl: View {
    let inSettings: Bool
    @ObservedObject private var lang = LanguageManager.shared
    @AppStorage(AutoPaste.key) private var enabled = true
    @State private var trusted = false

    var body: some View {
        VStack(spacing: 0) {
            if inSettings {
                SettingsRow(
                    label: lang.l("paste.auto"), icon: "doc.on.clipboard",
                    caption: lang.l(enabled ? "paste.auto.description" : "paste.copyOnly")
                ) {
                    Toggle("", isOn: $enabled).labelsHidden()
                }
            }
            if enabled && !trusted {
                HStack(spacing: 6) {
                    Text(lang.l(inSettings ? "paste.access" : "paste.copyOnly"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(lang.l("paste.authorize")) {
                        AutoPaste.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, inSettings ? 10 : 6)
                .padding(.top, inSettings ? 0 : 6)
            }
        }
        .onAppear { trusted = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            trusted = AXIsProcessTrusted()
        }
    }
}
