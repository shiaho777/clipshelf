import SwiftUI
import Combine
import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class RowHoverTracker {
    static let shared = RowHoverTracker()
    private(set) var itemID: UUID?

    func set(_ id: UUID?) {
        guard itemID != id else { return }
        itemID = id
    }
}

struct SourceAppIcon: View {
    let bundleID: String?
    var size: CGFloat = 12

    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        return c
    }()

    private static let missingIcons: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 64
        return cache
    }()

    static func clearCache() {
        missingIcons.removeAllObjects()
        cache.removeAllObjects()
    }

    static func cachedImage(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let key = bundleID as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if let retry = missingIcons.object(forKey: key), retry.timeIntervalSinceNow > 0 { return nil }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            missingIcons.setObject(NSDate(timeIntervalSinceNow: 3), forKey: key)
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 32, height: 32)
        cache.setObject(icon, forKey: key)
        return icon
    }

    var body: some View {
        if let img = Self.cachedImage(for: bundleID) {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }
}

enum SecretMasker {
    private static let patterns: [String] = [
        #"sk-[A-Za-z0-9_\-]{8,}"#,
        #"AKIA[0-9A-Z]{16}"#,
        #"ghp_[A-Za-z0-9]{10,}"#,
        #"gho_[A-Za-z0-9]{10,}"#,
        #"github_pat_[A-Za-z0-9_]{10,}"#,
        #"xox[bpas]-[A-Za-z0-9\-]{8,}"#,
        #"AIza[A-Za-z0-9_\-]{10,}"#,
        #"-----BEGIN[A-Z ]*PRIVATE KEY-----"#,
        #"\b\d{4}[- ]?\d{4}[- ]?\d{4}[- ]?\d{4}\b"#,
    ]

    private static let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0) }

    private static func maskLongToken(_ token: String) -> String? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(" "), !t.contains("\n"), t.count >= 20, t.count <= 256 else { return nil }
        let letters = t.contains(where: { $0.isLetter })
        let digits = t.contains(where: { $0.isNumber })
        guard letters && digits else { return nil }
        return String(t.prefix(3)) + "••••••" + String(t.suffix(2))
    }

    private static let maskCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 256
        return c
    }()
    private static let noMaskSentinel: NSString = "\u{1}"

    private static func maskMatch(_ match: String) -> String {
        let t = match.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > 8 else { return "••••••" }
        return String(t.prefix(3)) + "••••••" + String(t.suffix(2))
    }

    static func clearCache() {
        maskCache.removeAllObjects()
    }

    static func masked(_ text: String) -> String? {
        let key = text as NSString
        guard key.length <= 1024 else { return computeMask(text) }
        if let hit = maskCache.object(forKey: key) {
            return hit == noMaskSentinel ? nil : hit as String
        }
        let result = computeMask(text)
        if let result {
            maskCache.setObject(result as NSString, forKey: key)
        } else {
            maskCache.setObject(noMaskSentinel, forKey: key)
        }
        return result
    }

    private static func computeMask(_ text: String) -> String? {
        var result = text
        var didMask = false
        for regex in regexes {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let found = ns.substring(with: m.range)
                result = (result as NSString).replacingCharacters(in: m.range, with: maskMatch(found))
                didMask = true
            }
        }
        if !didMask, let single = maskLongToken(result) {
            let words = result.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            if words.count == 1 { result = single; didMask = true }
        }
        return didMask ? result : nil
    }
}

struct ClipboardItemRow: View {

    let item: ClipboardItem
    @State private var colorFormat: ColorFormat?
    var image: NSImage? = nil
    var imageURL: URL? = nil
    var isFocused: Bool = false
    var keyboardFocus: Bool = false
    var compact: Bool = false
    var committed: Bool = false
    let onAction: (PanelAction) -> Void
    let onPin: () -> Void
    let onDelete: () -> Void
    var onPreview: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var onTransform: ((String) -> Void)? = nil
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    var highlighter: FuzzySearch.Highlighter? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var lang = LanguageManager.shared
    var isUnlocked: Bool = false
    var onUnlock: (() -> Void)? = nil
    var onReorder: ((UUID, Bool) -> Void)? = nil
    var filePaths: [String] = []
    @State private var loadedImage: NSImage?
    @Environment(\.shelfTheme) private var theme
    @State private var isHovered: Bool = false
    @State private var pressing = false
    private var pressed: Bool { pressing || committed }
    private var active: Bool { isFocused || isHovered || isSelected || pressed }
    private var rowInk: Color { pressed ? theme.onPrimary : DesignSystem.ink }
    private var rowFont: Font { .system(size: compact ? 16 : 21, weight: .semibold) }
    @State private var isDropTargeted: Bool = false
    @State private var isSecretRevealed: Bool = false

    private static let codeVerdictCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 256
        return c
    }()

    static func clearCaches() {
        codeVerdictCache.removeAllObjects()
        SecretMasker.clearCache()
        SourceAppIcon.clearCache()
    }

    private static func isCodeContent(_ content: String) -> Bool {
        let key = content as NSString
        if let hit = codeVerdictCache.object(forKey: key) { return hit.boolValue }
        let verdict = ContentDetector.looksLikeCode(content)
        if key.length <= 1024 { codeVerdictCache.setObject(NSNumber(value: verdict), forKey: key) }
        return verdict
    }

    private var cachedRowThumbnail: NSImage? {
        guard item.type == .image else { return nil }
        let fileName = imageURL?.lastPathComponent ?? item.imageFileName
        guard let fileName else { return nil }
        return ImageCache.shared.cachedThumbnail(for: fileName, maxPixelSize: ImageCache.panelThumbnailSize)
    }

    private var metaLine: some View {
        HStack(spacing: 5) {
            if item.isPinned {
                Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(.orange)
            }
            SourceAppIcon(bundleID: item.sourceBundleID, size: 14)
            if let name = item.sourceAppName, !name.isEmpty {
                Text(name).truncationMode(.tail)
                Text("·")
            }
            TimeAgoText(date: item.timestamp, language: lang.language)
            if item.useCount > 1 {
                Text("· \(item.useCount)×").monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(pressed ? theme.onPrimary : DesignSystem.secondary)
        .font(.system(size: 13, weight: .medium))
        .frame(height: 17)
        .lineLimit(1)
        .opacity(actionsVisible && compact ? 0 : pressed ? 0.85 : 1)
    }

    private var actionsVisible: Bool {
        (isHovered || isFocused && keyboardFocus) && onSelect == nil && (!item.isSensitive || isUnlocked)
    }

    private var rowText: String {
        item.text.textForDisplay(upTo: 2048)
    }

    var body: some View {
        let locked = item.isSensitive && !isUnlocked
        let isText = !locked && (item.type == .text || item.type == .richText)
        let content = locked || item.type == .image ? "" : rowText
        let detection = isText ? ContentDetector.analyze(content) : .empty
        let rawPreview = ClipboardItem.preview(of: content)
        let autoMasked = isText ? SecretMasker.masked(rawPreview) : nil
        let visiblePreview = isSecretRevealed ? rawPreview : (autoMasked ?? rawPreview)
        HStack(spacing: 14) {
            if onSelect != nil {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            if locked {
                HStack(spacing: 14) {
                    HistoryGlyph(symbol: "lock.fill", tint: .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lang.l("item.sensitive.title"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(lang.l("item.sensitive.unlockHint"))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            } else if item.type == .image {
                HStack(spacing: 14) {
                    if let nsImage = loadedImage ?? cachedRowThumbnail ?? image {
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 46, height: 46)
                            .clipShape(MochiRectangle(radius: 14))
                    } else {
                        MochiRectangle(radius: 14)
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 46, height: 46)
                            .overlay {
                                Image(systemName: "photo")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.tertiary)
                            }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if let ocr = OCRTextQuality.usableText(from: item.ocrText) {
                                let title = String(ocr.prefix(60).prefix(while: { !$0.isNewline }))
                                highlightedDisplayText(title, original: title)
                                    .font(rowFont)
                                    .foregroundStyle(rowInk)
                                    .lineLimit(1)
                            } else {
                                Text(lang.l("item.image"))
                                    .font(rowFont)
                                    .foregroundStyle(rowInk)
                            }
                            if item.isScreenshot {
                                TagBadge(
                                    lang.l("item.screenshot"),
                                    systemImage: "camera.viewfinder",
                                    color: .blue
                                )
                            }
                        }
                        metaLine
                    }
                }
            } else if item.type == .fileURL {
                HistoryGlyph(symbol: item.isScreenshot ? "camera.viewfinder" : "folder.fill", tint: .orange)
                let paths = filePaths.isEmpty ? item.filePaths : filePaths
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(paths.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? item.content)
                            .lineLimit(1)
                            .font(rowFont)
                            .foregroundStyle(rowInk)
                        if paths.count > 1 {
                            TagBadge("+\(paths.count - 1)", color: .orange, fontSize: 9)
                        }
                        if item.isScreenshot {
                            TagBadge(lang.l("item.screenshot"), color: .blue)
                        }
                    }
                    metaLine
                }
            } else {
                if detection.color != nil {
                    ColorSwatchView(detection: detection, currentFormat: $colorFormat)
                        .frame(width: 46)
                } else {
                    textGlyph(detection: detection, content: content)
                }
                let colorPreview = colorFormat.flatMap { detection.colorString(format: $0) }
                let shownPreview = colorPreview ?? visiblePreview
                let isAutoMaskedRow = autoMasked != nil && !isSecretRevealed
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if isAutoMaskedRow {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange.opacity(0.7))
                        }
                        highlightedDisplayText(shownPreview, original: rawPreview)
                            .lineLimit(2)
                            .font(rowFont)
                        if isAutoMaskedRow {
                            TagBadge(lang.l("item.secret.masked"), color: .orange)
                        }
                    }
                    metaLine
                }
            }
        }
        .padding(.trailing, onSelect == nil && !locked ? 28 : 0)
        .overlay(alignment: .trailing) {
            if active && !locked && onSelect == nil {
                Image(systemName: "return")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(pressed ? theme.onPrimary : theme.primary)
                    .offset(y: actionsVisible ? -11 : 0)
                    .transition(.opacity.combined(with: .scale))
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .overlay(alignment: .bottomTrailing) {
            if actionsVisible {
                HStack(spacing: 1) {
                    if autoMasked != nil {
                        rowActionButton(
                            icon: isSecretRevealed ? "eye.slash" : "eye",
                            color: .orange.opacity(0.8)
                        ) { isSecretRevealed.toggle() }
                        .help(lang.l("item.secret.toggle"))
                    }
                    if detection.isURL {
                        rowActionButton(icon: "arrow.up.right.square", color: .blue.opacity(0.7)) {
                            if let url = detection.url { NSWorkspace.shared.open(url) }
                        }
                        .help(lang.l("action.openURL"))
                    }
                    if detection.isFilePath {
                        rowActionButton(icon: "folder", color: .orange.opacity(0.7)) {
                            if let path = detection.filePath {
                                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                            }
                        }
                        .help(lang.l("action.openFinder"))
                    }
                    if item.type == .fileURL {
                        rowActionButton(icon: "folder", color: .orange.opacity(0.7)) {
                            if let first = filePaths.first ?? item.filePaths.first {
                                NSWorkspace.shared.selectFile(first, inFileViewerRootedAtPath: "")
                            }
                        }
                        .help(lang.l("action.openFinder"))
                    }
                    if item.type != .image && item.type != .fileURL {
                        rowActionButton(icon: "pencil", color: .accentColor) { onEdit?() }
                            .help(lang.l("action.edit"))
                    }
                    rowActionButton(icon: "eye", color: .secondary) { onPreview?() }
                        .help(lang.l("action.preview"))
                    rowActionButton(icon: item.isPinned ? "pin.slash.fill" : "pin", color: .orange.opacity(0.7), action: onPin)
                        .help(lang.l(item.isPinned ? "action.unpin" : "action.pin"))
                    rowActionButton(icon: "trash", color: .red, action: onDelete)
                        .help(lang.l("action.delete"))
                }
                .padding(.horizontal, 3)
                .background(DesignSystem.card, in: MochiRectangle(radius: 13))
                .offset(y: 4)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, 12)
        .background {
            MochiRectangle(radius: active ? 27 : 17)
                .fill(pressed ? theme.primary : active ? theme.container : DesignSystem.card)
        }
        .animation(reduceMotion ? nil : MochiSpring.standard.animation, value: active)
        .modifier(MochiRowPress(id: item.id, pressed: $pressing))
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : MochiSpring.standard.animation) {
                isHovered = hovering
            }
            if hovering || RowHoverTracker.shared.itemID == item.id {
                RowHoverTracker.shared.set(hovering ? item.id : nil)
                onHoverChange?(hovering)
            }
        }
        .overlay(alignment: .top) {
            if isDropTargeted && ClipboardDragSession.sourceItemID != item.id {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, 8)
            }
        }
        .onTapGesture {
            if item.isSensitive && !isUnlocked {
                Task { @MainActor in
                    do {
                        try await BiometricAuthService.shared.authenticateForSession(
                            reason: lang.l("biometric.unlockSensitive")
                        )
                        onUnlock?()
                    } catch {
                        UserNotifier.shared.show(LanguageManager.shared.l("biometric.failed"), kind: .warning)
                    }
                }
                return
            }
            if let onSelect {
                onSelect()
            } else {
                onAction(.click(NSApp.currentEvent))
            }
        }
        .contextMenu { RowMenu { contextActions(detection: detection) } }
        .onDrag {
            (NSApp.keyWindow as? FloatingPanel)?.endPress()
            ClipboardDragSession.begin(id: item.id)
            return drag.makeProvider()
        } preview: {
            dragPreview(locked: locked, preview: visiblePreview)
        }
        .onDrop(of: [.text, .plainText, .utf8PlainText, .image, .fileURL, .data], isTargeted: $isDropTargeted) { providers in
            drag.handleDrop(providers)
        }
        .onDisappear {
            pressing = false
            loadedImage = nil
            if RowHoverTracker.shared.itemID == item.id { RowHoverTracker.shared.set(nil) }
        }
        .task(id: item.id) {
            guard !Task.isCancelled else { return }
            if item.hasDeferredRichText {
                if !isFocused {
                    do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                }
                let task = Task.detached(priority: .utility) { [item] in item.prefetchRichText() }
                await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                return
            }
            guard item.type == .image, loadedImage == nil, image == nil else { return }
            if let cachedRowThumbnail {
                loadedImage = cachedRowThumbnail
                return
            }
            guard let fileName = imageURL?.lastPathComponent ?? item.imageFileName else { return }
            let task = Task.detached(priority: .utility) { [imageURL] () -> Data? in
                guard !Task.isCancelled else { return nil }
                return autoreleasepool {
                    ImageCache.shared.loadPanelThumbnail(for: fileName) {
                        guard !Task.isCancelled else { return nil }
                        let url = imageURL ?? AppStoragePaths.defaultStorageDirectory()
                            .appendingPathComponent("images", isDirectory: true)
                            .appendingPathComponent(fileName)
                        return try? Data(contentsOf: url, options: [.mappedIfSafe])
                    }
                }
            }
            let thumbnail = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled else { return }
            loadedImage = cachedRowThumbnail ?? thumbnail.flatMap(NSImage.init(data:))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(locked ? lang.l("item.sensitive.title") : accessibilityDescription(preview: visiblePreview))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(item.isPinned ? lang.l("action.unpin") : lang.l("action.pin"))
        .accessibilityIdentifier("clipboardItem-\(item.id.uuidString)")
    }


    @ViewBuilder
    private func contextActions(detection: ContentDetectionResult) -> some View {
        if item.isSensitive && !isUnlocked {
            Button {
                Task { @MainActor in
                    do {
                        try await BiometricAuthService.shared.authenticateForSession(
                            reason: lang.l("biometric.unlockSensitive")
                        )
                        onUnlock?()
                    } catch {
                        UserNotifier.shared.show(LanguageManager.shared.l("biometric.failed"), kind: .warning)
                    }
                }
            } label: {
                Label(lang.l("biometric.unlockSensitive"), systemImage: "lock.open")
            }
        } else {
            Button { onAction(.copy) } label: {
                Label(lang.l("action.copy"), systemImage: "doc.on.doc")
            }
            if item.type != .image {
                Button { onAction(.copyPlainText) } label: {
                    Label(lang.l("action.copyPlain"), systemImage: "textformat")
                }
            }
            if detection.isURL {
                Button {
                    if let url = detection.url { NSWorkspace.shared.open(url) }
                } label: {
                    Label(lang.l("action.openURL"), systemImage: "arrow.up.right.square")
                }
            }
            if detection.isFilePath {
                Button {
                    if let path = detection.filePath {
                        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                    }
                } label: {
                    Label(lang.l("action.openFinder"), systemImage: "folder")
                }
            }
            if item.type == .fileURL {
                Button {
                    if let first = filePaths.first ?? item.filePaths.first {
                        NSWorkspace.shared.selectFile(first, inFileViewerRootedAtPath: "")
                    }
                } label: {
                    Label(lang.l("action.openFinder"), systemImage: "folder")
                }
            }
            Button { onPreview?() } label: {
                Label(lang.l("action.preview"), systemImage: "eye")
            }
            if item.type != .image && item.type != .fileURL {
                Button { onEdit?() } label: {
                    Label(lang.l("action.edit"), systemImage: "pencil")
                }
            }
            Button { onPin() } label: {
                Label(item.isPinned ? lang.l("action.unpin") : lang.l("action.pin"), systemImage: item.isPinned ? "pin.slash" : "pin")
            }
            if item.type != .image && item.type != .fileURL {
                Menu(lang.l("action.transform")) {
                    ForEach(TextTransform.allCases, id: \.self) { transform in
                        Button(lang.l(transform.localizationKey)) {
                            if let result = transform.apply(item.content) {
                                onTransform?(result)
                            }
                        }
                    }
                }
            }
            Divider()
            Button(role: .destructive) { onDelete() } label: {
                Label(lang.l("action.delete"), systemImage: "trash")
            }
        }
    }

    private var drag: ClipboardItemDrag {
        ClipboardItemDrag(
            item: item, image: loadedImage ?? image, imageURL: imageURL, filePaths: filePaths,
            isUnlocked: isUnlocked, onReorder: onReorder
        )
    }

    @ViewBuilder
    private func textGlyph(detection: ContentDetectionResult, content: String) -> some View {
        if detection.isURL {
            HistoryGlyph(symbol: "link", tint: .blue)
        } else if detection.isFilePath {
            HistoryGlyph(symbol: "folder.fill", tint: .orange)
        } else if item.type == .richText {
            HistoryGlyph(symbol: "doc.richtext", tint: .teal)
        } else if content.utf8.count > 4096 {
            LongTextGlyph(text: item.text, fallback: sourceGlyph)
        } else {
            Self.isCodeContent(content) ? HistoryGlyph.code : sourceGlyph
        }
    }

    private var sourceGlyph: HistoryGlyph {
        switch item.sourceBundleID {
        case "com.apple.iCal": return HistoryGlyph(symbol: "calendar", tint: .pink)
        case "com.apple.Maps": return HistoryGlyph(symbol: "mappin.circle.fill", tint: .teal)
        default: return HistoryGlyph(symbol: "text.alignleft", tint: .orange)
        }
    }

    private func dragPreview(locked: Bool, preview: String) -> some View {
        HStack(spacing: 8) {
            if locked {
                Image(systemName: "lock.fill")
            } else if item.type == .image, let nsImage = cachedRowThumbnail ?? loadedImage ?? image {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 40, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: "doc.on.clipboard")
                    .foregroundStyle(.secondary)
            }
            Text(locked ? lang.l("item.sensitive.title") : item.type == .image ? (OCRTextQuality.usableText(from: item.ocrText) ?? lang.l("item.image")) : String(preview.prefix(48)))
                .font(.system(size: 11))
                .lineLimit(1)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.controlBackgroundColor)))
        .frame(width: 180)
    }

    private func accessibilityDescription(preview: String) -> String {
        let typeDesc: String
        switch item.type {
        case .text: typeDesc = lang.l("a11y.type.text")
        case .richText: typeDesc = lang.l("a11y.type.richText")
        case .image: typeDesc = lang.l("a11y.type.image")
        case .fileURL: typeDesc = lang.l("a11y.type.file")
        }
        var extras: [String] = []
        if item.isPinned { extras.append(lang.l("a11y.pinned")) }
        if item.isSensitive { extras.append(lang.l("a11y.sensitive")) }
        let suffix = extras.isEmpty ? "" : ", " + extras.joined(separator: ", ")
        let content = item.type == .image ? (item.recognizedText ?? lang.l("item.image")) : preview
        return "\(typeDesc)\(suffix): \(content)"
    }

    private func highlightedDisplayText(_ text: String, original: String) -> Text {
        guard let indices = highlighter?.matchedIndices(in: original), !indices.isEmpty else {
            return Text(text)
                .foregroundColor(rowInk)
        }
        let chars = Array(text)
        var result: Text?
        var i = 0
        while i < chars.count {
            let highlighted = indices.contains(i)
            var end = i
            while end + 1 < chars.count && indices.contains(end + 1) == highlighted { end += 1 }
            let piece = Text(String(chars[i...end]))
            let styled = highlighted
                ? piece.foregroundColor(pressed ? theme.onPrimary : theme.primary).fontWeight(.semibold)
                : piece.foregroundColor(rowInk)
            result = result.map { $0 + styled } ?? styled
            i = end + 1
        }
        return result ?? Text(text)
    }

    private func rowActionButton(icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(color)
                .frame(width: 24, height: 23)
                .contentShape(Rectangle())
        }
        .buttonStyle(ShelfButtonStyle())
    }
}

private struct RowMenu<Actions: View>: View {
    @ViewBuilder var actions: () -> Actions

    var body: some View { actions() }
}

private struct LongTextGlyph: View {
    let text: ClipboardText
    let fallback: HistoryGlyph
    @State private var code: ClipboardText?

    var body: some View {
        (code == text ? HistoryGlyph.code : fallback)
            .task(id: text) {
                do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
                let result = await ClipboardSearchService.inBackground(priority: .utility) { [text] in
                    !Task.isCancelled && ContentDetector.looksLikeCode(text.value)
                }
                guard !Task.isCancelled else { return }
                code = result ? text : nil
            }
    }
}

private struct HistoryGlyph: View {
    static var code: HistoryGlyph { HistoryGlyph(symbol: "chevron.left.forwardslash.chevron.right", tint: .purple) }

    let symbol: String
    let tint: Color

    var body: some View {
        let note = symbol == "text.alignleft"
        let calendar = symbol == "calendar"
        let map = symbol == "mappin.circle.fill"
        let foreground = note ? Color(shelfRGB: 0x885207) : calendar ? Color(shelfRGB: 0xb23751) : map ? Color(shelfRGB: 0x176e79) : tint
        let background = note ? Color(shelfRGB: 0xffedba) : calendar ? Color(shelfRGB: 0xffd9dc) : map ? Color(shelfRGB: 0xc8efdf) : tint.opacity(0.16)
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(foreground)
            .frame(width: 46, height: 46)
            .background(background, in: MochiRectangle(radius: 14))
    }
}

struct ColorSwatchView: View {
    let detection: ContentDetectionResult
    @Binding var currentFormat: ColorFormat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let formatString = detection.colorString(format: currentFormat ?? .hex) ?? ""

        Button(action: {
            let all = ColorFormat.allCases
            guard let i = all.firstIndex(of: currentFormat ?? .hex) else { return }
            let nextFormat = all[(i + 1) % all.count]
            let nextString = detection.colorString(format: nextFormat) ?? formatString
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(nextString, forType: .string)
            withAnimation(reduceMotion ? nil : MochiSpring.fast.animation) {
                currentFormat = nextFormat
            }
        }) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: detection.color ?? .clear))
                .frame(width: 46, height: 46)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
        }
        .buttonStyle(ShelfButtonStyle())
        .accessibilityLabel(lang.l("action.colorCopy"))
        .accessibilityValue(formatString)
        .help(lang.l("action.colorCopy") + " · " + formatString)
    }
}

class TimeTickPublisher {
    static let shared = TimeTickPublisher()
    let publisher: AnyPublisher<Date, Never>
    private init() {
        publisher = Timer.publish(every: 15, on: .main, in: .common)
            .autoconnect()
            .eraseToAnyPublisher()
    }
}

struct TimeAgoText: View {
    let date: Date
    let language: String
    @State private var now = Date()

    var body: some View {
        let label = abs(now.timeIntervalSince(date)) < 1
            ? LanguageManager.shared.l("time.justNow")
            : Self.formatter(for: language).localizedString(for: date, relativeTo: now)
        Text(label)
            .font(.system(size: 13, weight: .medium))
            .onReceive(TimeTickPublisher.shared.publisher) { newNow in
                now = newNow
            }
    }

    private static let formatterLock = NSLock()
    private static var formatterCache: [String: RelativeDateTimeFormatter] = [:]

    private static func formatter(for language: String) -> RelativeDateTimeFormatter {
        formatterLock.withLock {
            if let cached = formatterCache[language] { return cached }
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .abbreviated
            f.locale = Locale(identifier: language == "zh" ? "zh-Hans" : "en_US")
            formatterCache[language] = f
            return f
        }
    }
}
