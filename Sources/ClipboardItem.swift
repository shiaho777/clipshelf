import Foundation
import AppKit
import CryptoKit
import Compression

private final class CompressedPayload: Sendable {
    static let minimumSize = 1024
    let bytes: Data
    let originalCount: Int

    init?(_ input: UnsafeRawBufferPointer) {
        guard input.count >= Self.minimumSize, let source = input.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let capacity = input.count - input.count / 4
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { output.deallocate() }
        let length = compression_encode_buffer(output, capacity, source, input.count, nil, COMPRESSION_LZ4)
        guard length > 0 else { return nil }
        bytes = Data(bytes: output, count: length)
        originalCount = input.count
    }

    func prefixForDisplay(upTo count: Int) -> String? {
        guard count >= 0, count < originalCount / 4 - 2 else { return nil }
        let capacity = (count + 2) * 4
        let partial = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { output in
            let written = bytes.withUnsafeBytes { encoded in
                compression_decode_buffer(
                    output.baseAddress!, capacity, encoded.bindMemory(to: UInt8.self).baseAddress!,
                    encoded.count, nil, COMPRESSION_LZ4
                )
            }
            return String(decoding: output.prefix(written), as: UTF8.self)
        }
        guard partial.prefix(count + 2).count == count + 2 else { return nil }
        return partial
    }

    func decode(into output: UnsafeMutableBufferPointer<UInt8>) {
        let length = bytes.withUnsafeBytes { encoded in
            compression_decode_buffer(output.baseAddress!, originalCount, encoded.bindMemory(to: UInt8.self).baseAddress!, encoded.count, nil, COMPRESSION_LZ4)
        }
        precondition(length == originalCount)
    }
}

struct ClipboardText: Hashable, Sendable {
    private enum Storage: Sendable {
        case plain(String)
        case packed(CompressedPayload, Int)
    }

    private let storage: Storage

    init(_ text: String, compact: Bool = true) {
        if compact, text.utf8.count >= CompressedPayload.minimumSize {
            var source = text
            if let payload = source.withUTF8({ CompressedPayload(UnsafeRawBufferPointer($0)) }) {
                storage = .packed(payload, text.hashValue)
                return
            }
        }
        storage = .plain(text)
    }

    var value: String {
        switch storage {
        case .plain(let text): return text
        case .packed(let payload, _):
            return String(unsafeUninitializedCapacity: payload.originalCount) { output in
                payload.decode(into: output)
                return payload.originalCount
            }
        }
    }

    func textForDisplay(upTo count: Int) -> String {
        if case .packed(let payload, _) = storage, let prefix = payload.prefixForDisplay(upTo: count) {
            return prefix
        }
        return value
    }

    var isEmpty: Bool {
        if case .plain(let text) = storage { return text.isEmpty }
        return false
    }

    var storedByteCount: Int {
        switch storage {
        case .plain(let text): return text.utf8.count
        case .packed(let payload, _): return payload.bytes.count
        }
    }

    func hash(into hasher: inout Hasher) {
        switch storage {
        case .plain(let text): hasher.combine(text.hashValue)
        case .packed(_, let hash): hasher.combine(hash)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if case .packed(let a, _) = lhs.storage, case .packed(let b, _) = rhs.storage, a === b { return true }
        return lhs.value == rhs.value
    }
}

private enum RichTextPayload: Equatable, Sendable {
    case plain(Data)
    case packed(CompressedPayload)
    case deferred(SQLiteHistoryStore.PanelReader, Int64)

    init(_ data: Data, compact: Bool = true) {
        if compact, data.count >= CompressedPayload.minimumSize, let payload = data.withUnsafeBytes({ CompressedPayload($0) }) {
            self = .packed(payload)
        } else {
            self = .plain(data)
        }
    }

    var value: Data? {
        switch self {
        case .deferred(let reader, let row): return reader.richText(row: row)
        case .plain(let data): return data
        case .packed(let payload):
            var data = Data(count: payload.originalCount)
            data.withUnsafeMutableBytes { payload.decode(into: $0.bindMemory(to: UInt8.self)) }
            return data
        }
    }

    var storedBytes: Data {
        switch self {
        case .plain(let data): return data
        case .packed(let payload): return payload.bytes
        case .deferred: return Data()
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if case .packed(let a) = lhs, case .packed(let b) = rhs, a === b { return true }
        if case .deferred(let a, let i) = lhs, case .deferred(let b, let j) = rhs, a === b && i == j { return true }
        return lhs.value == rhs.value
    }
}

private final class FilePathCacheBox: NSObject {
    let paths: [String]

    init(_ paths: [String]) {
        self.paths = paths
    }
}

private enum ClipboardFilePathCache {
    private static let cache: NSCache<NSString, FilePathCacheBox> = {
        let cache = NSCache<NSString, FilePathCacheBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 512 * 1024
        return cache
    }()

    static func paths(for content: String) -> [String] {
        let length = content.utf8.count
        guard length <= 16 * 1024 else { return parse(content) }
        let key = content as NSString
        if let cached = cache.object(forKey: key) {
            return cached.paths
        }
        let paths = parse(content)
        cache.setObject(FilePathCacheBox(paths), forKey: key, cost: length * 2 + paths.count * 32)
        return paths
    }

    static func clear() {
        cache.removeAllObjects()
    }

    private static func parse(_ content: String) -> [String] {
        if content.first == "[",
           let data = content.data(using: .utf8),
           let paths = try? JSONDecoder().decode([String].self, from: data) {
            return paths
        }
        return content.components(separatedBy: "\n").filter { !$0.isEmpty }
    }
}

struct ClipboardItem: Identifiable, Codable, Equatable {
    let id: UUID
    private(set) var text: ClipboardText
    private var richText: RichTextPayload?
    var content: String {
        get { text.value }
        set { text = ClipboardText(newValue) }
    }
    var imageData: Data?
    var rtfData: Data? {
        get { richText?.value }
        set { richText = newValue.map { RichTextPayload($0) } }
    }

    var storedRTFByteCount: Int { richText?.storedBytes.count ?? 0 }

    mutating func deferRichText(to reader: SQLiteHistoryStore.PanelReader, row: Int64) {
        richText = .deferred(reader, row)
    }

    var hasDeferredRichText: Bool {
        if case .deferred = richText { return true }
        return false
    }

    func prefetchRichText() {
        if case .deferred(let reader, let row) = richText {
            _ = reader.richText(row: row, prefetch: true)
        }
    }

    func hashRichText(into hasher: inout Hasher) {
        guard let richText else {
            hasher.combine(-1)
            return
        }
        switch richText {
        case .plain(let bytes): hasher.combine(bytes.count)
        case .packed(let payload): hasher.combine(payload.originalCount)
        case .deferred:
            guard let data = richText.value else {
                hasher.combine(-1)
                return
            }
            hasher.combine(data.count)
            RichTextPayload(data).storedBytes.withUnsafeBytes { hasher.combine(bytes: $0) }
            return
        }
        richText.storedBytes.withUnsafeBytes { hasher.combine(bytes: $0) }
    }

    let type: ItemType
    var timestamp: Date
    var isPinned: Bool
    var useCount: Int
    var imageHash: String?
    var imageFileName: String?
    private(set) var ocrPayload: ClipboardText?
    var ocrText: String? {
        get { ocrPayload?.value }
        set { ocrPayload = newValue.map { ClipboardText($0) } }
    }
    var recognizedText: String? {
        guard let ocrText, !ocrText.isEmpty else { return nil }
        return ocrText
    }
    var sourceBundleID: String?
    var sourceAppName: String?
    var isSensitive: Bool
    var expiresAt: Date?
    var isScreenshot: Bool
    
    enum ItemType: String, Codable { case text, image, richText, fileURL }
    
    enum CodingKeys: String, CodingKey {
        case id, content, imageData, rtfData, type, timestamp, isPinned, useCount, imageHash, imageFileName, ocrText, sourceBundleID, sourceAppName, isSensitive, expiresAt, isScreenshot
    }
    
    init(id: UUID = UUID(), content: String = "", imageData: Data? = nil, rtfData: Data? = nil, type: ItemType = .text, timestamp: Date = Date(), isPinned: Bool = false, useCount: Int = 0, imageHash: String? = nil, imageFileName: String? = nil, ocrText: String? = nil, sourceBundleID: String? = nil, sourceAppName: String? = nil, isSensitive: Bool = false, expiresAt: Date? = nil, isScreenshot: Bool = false, compactText: Bool = true) {
        self.id = id
        self.text = ClipboardText(content, compact: compactText)
        self.imageData = imageData
        self.richText = rtfData.map { RichTextPayload($0, compact: compactText) }
        self.type = type
        self.timestamp = timestamp
        self.isPinned = isPinned
        self.useCount = useCount
        self.imageHash = imageHash
        self.imageFileName = imageFileName
        self.ocrPayload = ocrText.map { ClipboardText($0, compact: compactText) }
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.isSensitive = isSensitive
        self.expiresAt = expiresAt
        self.isScreenshot = isScreenshot
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = ClipboardText(try container.decodeIfPresent(String.self, forKey: .content) ?? "")
        richText = try container.decodeIfPresent(Data.self, forKey: .rtfData).map { RichTextPayload($0) }
        type = try container.decode(ItemType.self, forKey: .type)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        imageHash = try container.decodeIfPresent(String.self, forKey: .imageHash)
        imageFileName = try container.decodeIfPresent(String.self, forKey: .imageFileName)
        ocrPayload = try container.decodeIfPresent(String.self, forKey: .ocrText).map { ClipboardText($0) }
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        sourceAppName = try container.decodeIfPresent(String.self, forKey: .sourceAppName)
        isSensitive = try container.decodeIfPresent(Bool.self, forKey: .isSensitive) ?? false
        expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
        isScreenshot = try container.decodeIfPresent(Bool.self, forKey: .isScreenshot) ?? false
        if imageFileName == nil {
            imageData = try container.decodeIfPresent(Data.self, forKey: .imageData)
        } else {
            imageData = nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(rtfData, forKey: .rtfData)
        try container.encode(type, forKey: .type)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encode(useCount, forKey: .useCount)
        try container.encodeIfPresent(imageHash, forKey: .imageHash)
        try container.encodeIfPresent(imageFileName, forKey: .imageFileName)
        try container.encodeIfPresent(ocrText, forKey: .ocrText)
        try container.encodeIfPresent(sourceBundleID, forKey: .sourceBundleID)
        try container.encodeIfPresent(sourceAppName, forKey: .sourceAppName)
        if isSensitive { try container.encode(isSensitive, forKey: .isSensitive) }
        try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
        if isScreenshot { try container.encode(isScreenshot, forKey: .isScreenshot) }
    }
    
    var displayText: String {
        Self.preview(of: text.textForDisplay(upTo: 50))
    }

    static func preview(of content: String) -> String {
        let prefix = content.prefix(50)
        return prefix.endIndex == content.endIndex ? content : String(prefix) + "..."
    }
    
    var detection: ContentDetectionResult {
        (type == .image || type == .fileURL) ? .empty : ContentDetector.analyze(content)
    }

    static func clearFilePathCache() {
        ClipboardFilePathCache.clear()
    }

    var filePaths: [String] {
        guard type == .fileURL else { return [] }
        return ClipboardFilePathCache.paths(for: content)
    }
    
    static func == (lhs: ClipboardItem, rhs: ClipboardItem) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && lhs.imageData == rhs.imageData &&
        lhs.richText == rhs.richText && lhs.type == rhs.type && lhs.timestamp == rhs.timestamp &&
        lhs.isPinned == rhs.isPinned && lhs.useCount == rhs.useCount && lhs.imageHash == rhs.imageHash &&
        lhs.imageFileName == rhs.imageFileName && lhs.ocrPayload == rhs.ocrPayload &&
        lhs.sourceBundleID == rhs.sourceBundleID && lhs.sourceAppName == rhs.sourceAppName &&
        lhs.isSensitive == rhs.isSensitive && lhs.expiresAt == rhs.expiresAt &&
        lhs.isScreenshot == rhs.isScreenshot
    }
    
    static func hash(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }
}
