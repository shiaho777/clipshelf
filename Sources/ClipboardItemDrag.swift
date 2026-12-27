import AppKit
import UniformTypeIdentifiers

enum ClipboardDragSession {
    static var sourceItemID: UUID?
    static var isActive = false
    static var startedAt: Date?

    private static let staleThreshold: TimeInterval = 15

    static func begin(id: UUID) {
        sourceItemID = id
        isActive = true
        startedAt = Date()
    }

    static func end() {
        sourceItemID = nil
        isActive = false
        startedAt = nil
    }

    static var isAlive: Bool {
        guard isActive else { return false }
        if let startedAt, Date().timeIntervalSince(startedAt) > staleThreshold {
            end()
            return false
        }
        return true
    }
}

struct ClipboardItemDrag {
    let item: ClipboardItem
    let image: NSImage?
    let imageURL: URL?
    let filePaths: [String]
    let isUnlocked: Bool
    let onReorder: ((UUID, Bool) -> Void)?

    func makeProvider() -> NSItemProvider {
        if item.isSensitive && !isUnlocked {
            return NSItemProvider(object: "" as NSString)
        }

        let provider: NSItemProvider
        switch item.type {
        case .text:
            provider = NSItemProvider(object: item.content as NSString)
            registerTextRepresentations(item.content, on: provider)
        case .richText:
            provider = NSItemProvider(object: item.content as NSString)
            registerTextRepresentations(item.content, on: provider)
            if let rtf = item.rtfData {
                let rtfData = rtf
                provider.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { completion in
                    completion(rtfData, nil)
                    return nil
                }
            }
        case .image:
            provider = makeImageDragProvider()
        case .fileURL:
            provider = makeFileURLDragProvider()
        }

        provider.suggestedName = dragSuggestedName
        let sourceID = item.id
        provider.registerDataRepresentation(forTypeIdentifier: Self.reorderTypeID, visibility: .ownProcess) { completion in
            completion(sourceID.uuidString.data(using: .utf8), nil)
            return nil
        }
        return provider
    }

    private func makeImageDragProvider() -> NSItemProvider {
        let fileURL = imageFileURLForDrag()
        let resolvedImage = image ?? loadImageForDrag()
        let provider: NSItemProvider

        if let img = resolvedImage {
            provider = NSItemProvider(object: img)
            registerImageDataRepresentations(for: img, fileURL: fileURL, on: provider)
        } else if let fileURL {
            let typeIdentifier = imageTypeIdentifier(for: fileURL)
            provider = NSItemProvider()
            registerImageFileRepresentation(fileURL: fileURL, typeIdentifier: typeIdentifier, on: provider)
            if let data = try? Data(contentsOf: fileURL), !data.isEmpty {
                let payload = data
                provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) { completion in
                    completion(payload, nil)
                    return nil
                }
            }
        } else {
            return NSItemProvider()
        }

        if let fileURL {
            let typeIdentifier = imageTypeIdentifier(for: fileURL)
            registerImageFileRepresentation(fileURL: fileURL, typeIdentifier: typeIdentifier, on: provider)
        }
        return provider
    }

    private func registerImageDataRepresentations(for img: NSImage, fileURL: URL?, on provider: NSItemProvider) {
        if let fileURL, let fileData = try? Data(contentsOf: fileURL), !fileData.isEmpty {
            let typeIdentifier = imageTypeIdentifier(for: fileURL)
            let payload = fileData
            provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) { completion in
                completion(payload, nil)
                return nil
            }
            if typeIdentifier != UTType.png.identifier {
                if let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    let pngData = png
                    provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
                        completion(pngData, nil)
                        return nil
                    }
                }
            }
            return
        }

        if let tiff = img.tiffRepresentation {
            let tiffData = tiff
            provider.registerDataRepresentation(forTypeIdentifier: UTType.tiff.identifier, visibility: .all) { completion in
                completion(tiffData, nil)
                return nil
            }
            if let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                let pngData = png
                provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
                    completion(pngData, nil)
                    return nil
                }
            }
        }
    }

    private func registerImageFileRepresentation(fileURL: URL, typeIdentifier: String, on provider: NSItemProvider) {
        let stableURL = fileURL
        provider.registerFileRepresentation(
            forTypeIdentifier: typeIdentifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(stableURL, true, nil)
            return nil
        }
    }

    private func imageTypeIdentifier(for fileURL: URL) -> String {
        UTType(filenameExtension: fileURL.pathExtension)?.identifier ?? UTType.png.identifier
    }

    private func makeFileURLDragProvider() -> NSItemProvider {
        let paths = filePaths.isEmpty ? item.filePaths : filePaths
        guard let first = paths.first, FileManager.default.fileExists(atPath: first) else {
            let text = paths.isEmpty ? item.content : paths.joined(separator: "\n")
            let provider = NSItemProvider(object: text as NSString)
            registerTextRepresentations(text, on: provider)
            return provider
        }

        let firstURL = URL(fileURLWithPath: first)
        let provider = NSItemProvider(contentsOf: firstURL) ?? NSItemProvider(object: first as NSString)
        for path in paths.dropFirst() where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            let typeIdentifier = UTType(filenameExtension: url.pathExtension)?.identifier
                ?? UTType.data.identifier
            let stableURL = url
            provider.registerFileRepresentation(
                forTypeIdentifier: typeIdentifier,
                fileOptions: [],
                visibility: .all
            ) { completion in
                completion(stableURL, false, nil)
                return nil
            }
        }
        registerTextRepresentations(paths.joined(separator: "\n"), on: provider)
        return provider
    }

    private var dragSuggestedName: String {
        switch item.type {
        case .image:
            return item.imageFileName ?? "ClipShelf-Image.png"
        case .fileURL:
            return URL(fileURLWithPath: (filePaths.isEmpty ? item.filePaths : filePaths).first ?? "file").lastPathComponent
        default:
            let trimmed = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "ClipShelf-Text" }
            return String(trimmed.prefix(32))
        }
    }

    private func registerTextRepresentations(_ text: String, on provider: NSItemProvider) {
        let data = text.data(using: .utf8)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
    }

    private func loadImageForDrag() -> NSImage? {
        if let imageURL, let data = try? Data(contentsOf: imageURL), let img = NSImage(data: data) {
            return img
        }
        if let fileName = item.imageFileName {
            let url = AppStoragePaths.defaultStorageDirectory()
                .appendingPathComponent("images", isDirectory: true)
                .appendingPathComponent(fileName)
            if let data = try? Data(contentsOf: url), let img = NSImage(data: data) {
                return img
            }
        }
        return nil
    }

    private func imageFileURLForDrag() -> URL? {
        if let imageURL, FileManager.default.fileExists(atPath: imageURL.path) {
            return imageURL
        }
        if let fileName = item.imageFileName {
            let url = AppStoragePaths.defaultStorageDirectory()
                .appendingPathComponent("images", isDirectory: true)
                .appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private static let reorderTypeID = "com.nicebro.clipshelf.item-id"

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        if let sourceID = ClipboardDragSession.sourceItemID, sourceID != item.id {
            ClipboardDragSession.end()
            onReorder?(sourceID, true)
            return true
        }

        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(Self.reorderTypeID) }) {
            provider.loadDataRepresentation(forTypeIdentifier: Self.reorderTypeID) { data, _ in
                guard let data,
                      let raw = String(data: data, encoding: .utf8),
                      let sourceID = UUID(uuidString: raw),
                      sourceID != self.item.id
                else {
                    DispatchQueue.main.async { ClipboardDragSession.end() }
                    return
                }
                DispatchQueue.main.async {
                    ClipboardDragSession.end()
                    self.onReorder?(sourceID, true)
                }
            }
            return true
        }

        ClipboardDragSession.end()
        return false
    }
}
