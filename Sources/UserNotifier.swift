import AppKit
import SwiftUI
import Combine

@MainActor
final class UserNotifier: ObservableObject {
    enum Kind {
        case info
        case warning
    }

    struct Notice: Equatable {
        let message: String
        let kind: Kind
        let createdAt: Date
    }

    static let shared = UserNotifier()

    @Published private(set) var latest: Notice?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(_ message: String, kind: Kind = .info, duration: TimeInterval = 4.0) {
        let notice = Notice(message: message, kind: kind, createdAt: Date())
        latest = notice
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.latest == notice {
                self.latest = nil
            }
        }
        if kind == .warning {
            StatusItemController.shared.showWarningBadge(message)
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        latest = nil
    }
}

struct NoticeBanner: View {
    @ObservedObject private var notifier = UserNotifier.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        Group {
            if let notice = notifier.latest {
                HStack(spacing: 6) {
                    Image(systemName: notice.kind == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(notice.kind == .warning ? .orange : .accentColor)
                    Text(notice.message)
                        .font(.system(size: 11))
                        .lineLimit(2)
                        .foregroundStyle(.primary.opacity(0.9))
                    Spacer(minLength: 4)
                    Button {
                        notifier.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(ShelfButtonStyle())
                    .accessibilityLabel(lang.l("button.cancel"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill((notice.kind == .warning ? Color.orange : Color.accentColor).opacity(0.1))
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .transition(.opacity.combined(with: .offset(y: -4)))
                .accessibilityLabel(notice.message)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: notifier.latest)
    }
}
