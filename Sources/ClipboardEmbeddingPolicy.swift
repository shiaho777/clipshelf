import Foundation

enum ClipboardEmbeddingPolicy {
    static let startupWarmLimit = 500

    static let scalarLimit = 256

    struct Segments: Sendable {
        private var vectors: [Data: [Float32]] = [:]
        private var keys: [Data] = []
        private var next = 0
        private static let limit = 64

        var count: Int { keys.count }

        mutating func embedding(for text: String, encode: (String) -> [Float32]?) -> [Float32]? {
            guard text.utf8.count > scalarLimit * 2 else {
                return ClipboardEmbeddingPolicy.embedding(for: text, encode: encode)
            }
            return ClipboardEmbeddingPolicy.embedding(for: text) { segment in
                let key = Data(segment.utf8)
                if let existing = vectors[key] { return existing }
                guard let vector = encode(segment), !vector.isEmpty else { return nil }
                if keys.count == Self.limit {
                    vectors.removeValue(forKey: keys[next])
                    keys[next] = key
                    next = (next + 1) % Self.limit
                } else {
                    keys.append(key)
                }
                vectors[key] = vector
                return vector
            }
        }
    }

    static func embedding(for text: String, encode: (String) -> [Float32]?) -> [Float32]? {
        guard !text.isEmpty, !Task.isCancelled else { return nil }
        if text.utf8.count <= scalarLimit { return encode(text) }

        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var sum: [Double] = []
        var weight = 0
        while start < scalars.endIndex {
            guard !Task.isCancelled else { return nil }
            var end = start
            var length = 0
            var boundary: (String.Index, Int)?
            while end < scalars.endIndex, length < scalarLimit {
                let scalar = scalars[end]
                scalars.formIndex(after: &end)
                length += 1
                if length >= scalarLimit * 3 / 4, scalar.properties.isWhitespace {
                    boundary = (end, length)
                }
            }
            if end == scalars.endIndex {
                if start == scalars.startIndex { return encode(text) }
            } else if let boundary {
                (end, length) = boundary
            }
            let vector = autoreleasepool { encode(String(scalars[start..<end])) }
            start = end
            guard let vector, !vector.isEmpty else { continue }
            if sum.isEmpty { sum = Array(repeating: 0, count: vector.count) }
            guard vector.count == sum.count else { continue }
            for index in sum.indices { sum[index] += Double(vector[index]) * Double(length) }
            weight += length
        }
        guard weight > 0 else { return nil }
        return sum.map { Float32($0 / Double(weight)) }
    }

    static func isEligible(_ item: ClipboardItem) -> Bool {
        item.type != .image && !item.text.isEmpty && !item.isSensitive
    }

    static func startupWarmItems(from items: [ClipboardItem], limit: Int = startupWarmLimit) -> [ClipboardItem] {
        guard limit > 0 else { return [] }
        if items.count <= limit {
            return items
        }
        return Array(items.prefix(limit))
    }
}
