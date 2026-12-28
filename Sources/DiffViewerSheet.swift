import SwiftUI
import AppKit

struct DiffViewerSheet: View {
    @ObservedObject private var lang = LanguageManager.shared
    let itemA: ClipboardItem
    let itemB: ClipboardItem
    @Environment(\.popupWindowDismiss) private var dismissPopup

    var body: some View {
        let hunks = DiffEngine.diff(old: itemA.content, new: itemB.content)
        let insertionCount = hunks.reduce(0) { count, hunk in
            if case .insert = hunk.operation { return count + 1 }
            return count
        }
        let deletionCount = hunks.reduce(0) { count, hunk in
            if case .delete = hunk.operation { return count + 1 }
            return count
        }
        VStack(spacing: 0) {
            SheetHeader(lang.l("diff.title"), onClose: { dismissPopup() })

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunks.enumerated()), id: \.offset) { _, hunk in
                        DiffLineView(hunk: hunk)
                    }
                }
                .padding(.vertical, 8)
                .textSelection(.enabled)
            }
            .frame(maxHeight: .infinity)
            .background(Color(NSColor.textBackgroundColor).opacity(0.55))

            SheetFooter {
                HStack(spacing: DesignSystem.Spacing.md) {
                    Label("\(insertionCount)", systemImage: "plus")
                        .font(.system(size: DesignSystem.FontSize.caption, weight: .medium))
                        .foregroundColor(.green)
                    Label("\(deletionCount)", systemImage: "minus")
                        .font(.system(size: DesignSystem.FontSize.caption, weight: .medium))
                        .foregroundColor(.red.opacity(0.85))
                }
                Spacer()
                Button { copyDiffToClipboard(hunks) } label: {
                    Label(lang.l("diff.copy"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
        }
        .standardPopupLayout()
    }

    private func copyDiffToClipboard(_ hunks: [DiffHunk]) {
        let diffText = hunks.map { hunk -> String in
            switch hunk.operation {
            case .equal(let l):  return "  " + l
            case .insert(let l): return "+ " + l
            case .delete(let l): return "- " + l
            }
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diffText, forType: .string)
    }
}

private struct DiffLineView: View {
    let hunk: DiffHunk

    var body: some View {
        HStack(spacing: 0) {
            Text(gutterChar)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(gutterColor)
                .frame(width: 22, alignment: .center)
                .padding(.vertical, 2)

            Text(hunk.line.isEmpty ? " " : hunk.line)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(textColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
                .padding(.trailing, 8)
        }
        .padding(.horizontal, 6)
        .background(backgroundColor)
    }

    private var gutterChar: String {
        switch hunk.operation {
        case .equal:  return " "
        case .insert: return "+"
        case .delete: return "−"
        }
    }

    private var backgroundColor: Color {
        switch hunk.operation {
        case .equal:  return .clear
        case .insert: return Color.green.opacity(0.10)
        case .delete: return Color.red.opacity(0.10)
        }
    }

    private var textColor: Color {
        switch hunk.operation {
        case .equal:  return .primary.opacity(0.80)
        case .insert: return Color.green
        case .delete: return Color.red.opacity(0.88)
        }
    }

    private var gutterColor: Color {
        switch hunk.operation {
        case .equal:  return Color(NSColor.tertiaryLabelColor)
        case .insert: return Color.green
        case .delete: return Color.red.opacity(0.88)
        }
    }
}
