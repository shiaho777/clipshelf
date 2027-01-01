import SwiftUI
import UniformTypeIdentifiers

final class AddHistoryDraft: ObservableObject {
    @Published var isImage = false
    @Published var text = ""
    @Published var image: ManualHistoryImage?
    var isSaving = false

    func clear() {
        text = ""
        image = nil
        isImage = false
    }
}

struct AddHistoryItemSheet: View {
    let clipboardManager: ClipboardManager
    @ObservedObject private var lang = LanguageManager.shared
    @Environment(\.popupWindowDismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var draft: AddHistoryDraft
    let onAdded: (ClipboardItem) -> Void
    @State private var showPicker = false
    @State private var targeted = false
    @State private var loading: Task<Void, Never>?
    @State private var saving: Task<Void, Never>?
    @State private var error: ManualHistoryError?
    @FocusState private var editing: Bool
    @Namespace private var tabs

    private var canAdd: Bool {
        guard saving == nil else { return false }
        if !draft.isImage { return ManualHistoryInput.hasContent(draft.text) }
        return draft.image != nil && loading == nil && error != .invalidImage && error != .tooLarge
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(lang.l("history.add.title"), onClose: saving == nil ? { cancel() } : nil)
            VStack(spacing: 12) {
                HStack(spacing: 4) {
                    ShelfTab(title: lang.l("filter.text"), icon: "text.alignleft", selected: !draft.isImage, namespace: tabs) {
                        selectImage(false)
                    }
                    ShelfTab(title: lang.l("filter.image"), icon: "photo", selected: draft.isImage, namespace: tabs) {
                        selectImage(true)
                    }
                }
                if draft.isImage {
                    imageEditor
                } else {
                    textEditor
                }
                if let error {
                    Label(lang.l(error.rawValue), systemImage: "exclamationmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .disabled(saving != nil)
            SheetFooter {
                Button(lang.l("button.cancel")) { cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving != nil)
                Spacer()
                if saving != nil { ProgressView().controlSize(.small) }
                Button(lang.l("history.add.save"), action: save)
                    .buttonStyle(MochiFilledButton())
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canAdd)
            }
        }
        .standardPopupLayout(size: WindowLayout.editorSize)
        .onAppear { editing = !draft.isImage }
        .onDisappear {
            loading?.cancel()
            saving?.cancel()
        }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: ManualHistoryImage.types) { result in
            switch result {
            case .success(let url): load(.file(url))
            case .failure: error = .invalidImage
            }
        }
    }

    private var textEditor: some View {
        TextEditor(text: $draft.text)
            .font(.system(size: 14))
            .lineSpacing(3)
            .focused($editing)
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .standardEditorSurface()
            .overlay(alignment: .topLeading) {
                if draft.text.isEmpty {
                    Text(lang.l("history.add.placeholder"))
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 15)
                        .padding(.top, 11)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: DesignSystem.Radius.editor, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(editing ? 0.6 : 0), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel(lang.l("history.add.placeholder"))
            .onChange(of: draft.text) { _ in if !draft.isImage { error = nil } }
    }

    private var imageEditor: some View {
        VStack(spacing: 12) {
            Button { showPicker = true } label: {
                Group {
                    if loading != nil {
                        ProgressView().controlSize(.small)
                    } else if let image = draft.image {
                        VStack(spacing: 8) {
                            Image(decorative: image.preview, scale: 1)
                                .resizable()
                                .scaledToFit()
                            Text("\(image.width) × \(image.height) · \(image.fileExtension.uppercased())")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                            Text(lang.l("history.add.drop"))
                                .font(.system(size: 13, weight: .medium))
                            Text(lang.l("history.add.formats"))
                                .font(.system(size: 11))
                                .lineSpacing(4)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.accentColor.opacity(targeted ? 0.12 : 0.035))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor.opacity(targeted ? 1 : 0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(lang.l("history.add.choose"))
            .dropDestination(for: URL.self) { urls, _ in
                guard saving == nil, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                load(.file(url))
                return true
            } isTargeted: { targeted = $0 }
            HStack(spacing: 12) {
                Button(lang.l(draft.image == nil ? "history.add.choose" : "history.add.replace")) { showPicker = true }
                Button(lang.l("history.add.paste")) {
                    do {
                        load(try .pasted(from: .general))
                    } catch {
                        self.error = .invalidImage
                    }
                }
                .keyboardShortcut("v", modifiers: .command)
            }
        }
    }

    private func selectImage(_ value: Bool) {
        guard value != draft.isImage else { return }
        loading?.cancel()
        loading = nil
        error = nil
        withAnimation(reduceMotion ? nil : MochiSpring.control.animation) {
            draft.isImage = value
        }
        editing = !value
    }

    private func load(_ source: ManualHistoryImage.Source) {
        guard saving == nil else { return }
        loading?.cancel()
        error = nil
        loading = Task { @MainActor in
            let worker = Task.detached(priority: .userInitiated) { try ManualHistoryImage(source: source) }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            loading = nil
            switch result {
            case .success(let loaded): draft.image = loaded
            case .failure(let reason): error = reason as? ManualHistoryError ?? .invalidImage
            }
        }
    }

    private func cancel() {
        dismiss()
        draft.clear()
    }

    private func save() {
        guard canAdd else { return }
        let input: ManualHistoryInput
        if draft.isImage {
            guard let image = draft.image else { return }
            input = .image(image)
        } else {
            input = .text(draft.text)
        }
        error = nil
        draft.isSaving = true
        saving = Task { @MainActor in
            defer {
                saving = nil
                draft.isSaving = false
            }
            do {
                let item = try await clipboardManager.addManualItem(input)
                onAdded(item)
            } catch is CancellationError {
                return
            } catch {
                self.error = error as? ManualHistoryError ?? .saveFailed
            }
        }
    }
}
