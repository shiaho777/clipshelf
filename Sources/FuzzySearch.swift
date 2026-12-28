import Foundation

enum FuzzySearch {
    static func matchedIndices(query: String, in text: String) -> Set<Int>? {
        Highlighter(query)?.matchedIndices(in: text)
    }

    struct Highlighter {
        private let tokens: [String]

        init?(_ query: String) {
            tokens = query.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().split(separator: " ").map(String.init)
            if tokens.isEmpty { return nil }
        }

        func matchedIndices(in text: String) -> Set<Int>? {
            let lower = String(text.prefix(512)).lowercased()
            var indices = Set<Int>()
            for token in tokens {
                guard let range = lower.range(of: token) else {
                    return subsequenceIndices(in: lower)
                }
                let start = lower.distance(from: lower.startIndex, to: range.lowerBound)
                let length = lower.distance(from: range.lowerBound, to: range.upperBound)
                indices.formUnion(start..<(start + length))
            }
            return indices
        }

        private func subsequenceIndices(in text: String) -> Set<Int>? {
            var indices = Set<Int>()
            for token in tokens {
                var iterator = token.unicodeScalars.makeIterator()
                var next = iterator.next()
                for (index, scalar) in text.unicodeScalars.enumerated() where scalar == next {
                    indices.insert(index)
                    next = iterator.next()
                    if next == nil { break }
                }
                if next != nil { return nil }
            }
            return indices
        }
    }

    struct ParsedQuery {
        var textTokens: [String]
        var appFilter: String?
        var typeFilter: ClipboardItem.ItemType?

        var hasMetadataFilters: Bool { appFilter != nil || typeFilter != nil }
        var hasTextQuery: Bool { !textTokens.isEmpty }
    }

    static func parseQuery(_ query: String) -> ParsedQuery {
        let tokens = query.lowercased().split(separator: " ").map(String.init)
        var result = ParsedQuery(textTokens: [])
        for token in tokens {
            if token.hasPrefix("app:") {
                result.appFilter = String(token.dropFirst(4))
            } else if token.hasPrefix("type:") {
                let val = String(token.dropFirst(5))
                switch val {
                case "image": result.typeFilter = .image
                case "text": result.typeFilter = .text
                case "rich", "richtext": result.typeFilter = .richText
                case "file", "files", "fileurl", "url": result.typeFilter = .fileURL
                default: result.textTokens.append(token)
                }
            } else {
                result.textTokens.append(token)
            }
        }
        return result
    }

    static func search(_ query: String, in items: [ClipboardItem], limit: Int? = nil) -> [ClipboardItem] {
        search(query, in: items, limit: limit, where: nil)
    }

    static func search<S: Sequence>(
        _ query: String,
        in items: S,
        limit: Int? = nil,
        where predicate: ((ClipboardItem) -> Bool)? = nil
    ) -> [ClipboardItem] where S.Element == ClipboardItem {
        var ranking = Ranking<ClipboardItem>(parsed: parseQuery(query.trimmingCharacters(in: .whitespacesAndNewlines)), limit: limit)
        for item in items {
            if Task.isCancelled || ranking.isComplete { break }
            if predicate?(item) != false { ranking.consider(item, value: item) }
        }
        return ranking.results
    }

    struct Ranking<Value> {
        private let parsed: ParsedQuery
        private let scalars: [[Unicode.Scalar]]
        private let tokenBytes: [[UInt8]]
        private let requiredUncasedBytes: [UInt8]
        private let limit: Int?
        private var heap: ScoreHeap<Value>
        private var matches = 0
        private var lastSource: (bundleID: String?, name: String?, accepted: Bool)?

        init(parsed: ParsedQuery, limit: Int?) {
            self.parsed = parsed
            self.scalars = parsed.textTokens.map { Array($0.unicodeScalars) }
            self.tokenBytes = parsed.textTokens.map { Array($0.utf8) }
            self.requiredUncasedBytes = parsed.textTokens.map { token in
                token.unicodeScalars.filter {
                    (48...57).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
                }.flatMap { $0.utf8 }
            }.max(by: { $0.count < $1.count }) ?? []
            self.limit = limit
            self.heap = ScoreHeap(limit: limit)
        }

        var results: [Value] { heap.sortedItems() }

        var isComplete: Bool {
            guard let limit else { return false }
            return limit <= 0 || (!parsed.hasTextQuery && matches >= limit)
        }

        mutating func consider(_ item: ClipboardItem, value: Value) {
            if let type = parsed.typeFilter, item.type != type { return }
            if let app = parsed.appFilter {
                if let lastSource, lastSource.bundleID == item.sourceBundleID, lastSource.name == item.sourceAppName {
                    if !lastSource.accepted { return }
                } else {
                    let accepted = item.sourceBundleID?.lowercased().contains(app) == true
                        || item.sourceAppName?.lowercased().contains(app) == true
                    lastSource = (item.sourceBundleID, item.sourceAppName, accepted)
                    if !accepted { return }
                }
            }
            let score: Int
            if parsed.hasTextQuery {
                let original = item.type == .image ? (item.ocrText ?? "") : item.content
                if !requiredUncasedBytes.isEmpty,
                   original.utf8.withContiguousStorageIfAvailable({ containsSubsequence(requiredUncasedBytes, in: $0) }) == false {
                    return
                }
                let lower = original.lowercased()
                if lower.utf8.count >= 96,
                   lower.utf8.withContiguousStorageIfAvailable({ bytes in
                       tokenBytes.allSatisfy { containsSubsequence($0, in: bytes) }
                   }) == false { return }
                var total = 0
                for token in scalars {
                    guard let part = subsequenceScore(queryScalars: token, in: lower, original: original) else { return }
                    total += part
                }
                if parsed.textTokens.allSatisfy({ lower.contains($0) }) {
                    score = 1000 + scoreExactMatch(tokens: parsed.textTokens, in: lower, original: original)
                } else {
                    score = min(999, total)
                }
            } else {
                score = 0
            }
            heap.push(score: score, offset: matches, item: value)
            matches += 1
        }
    }

    private static func containsSubsequence(_ token: [UInt8], in bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var offset = 0
        for byte in token {
            guard offset < bytes.count, let start = bytes.baseAddress,
                  let found = memchr(start + offset, Int32(byte), bytes.count - offset) else { return false }
            offset = UnsafeRawPointer(start).distance(to: UnsafeRawPointer(found)) + 1
        }
        return true
    }

    private struct ScoreHeap<Value> {
        private var entries: [(score: Int, offset: Int, item: Value)] = []
        private let limit: Int?

        init(limit: Int?) {
            self.limit = limit
            if let limit { entries.reserveCapacity(max(0, min(limit, 1024))) }
        }

        private func worse(_ a: (score: Int, offset: Int, item: Value), _ b: (score: Int, offset: Int, item: Value)) -> Bool {
            if a.score != b.score { return a.score < b.score }
            return a.offset > b.offset
        }

        mutating func push(score: Int, offset: Int, item: Value) {
            guard let limit else {
                entries.append((score, offset, item))
                return
            }
            if entries.count < limit {
                entries.append((score, offset, item))
                siftUp(entries.count - 1)
                return
            }
            guard let root = entries.first else { return }
            if score > root.score || (score == root.score && offset < root.offset) {
                entries[0] = (score, offset, item)
                siftDown(0)
            }
        }

        private mutating func siftUp(_ start: Int) {
            var index = start
            while index > 0 {
                let parent = (index - 1) / 2
                guard worse(entries[index], entries[parent]) else { break }
                entries.swapAt(index, parent)
                index = parent
            }
        }

        private mutating func siftDown(_ start: Int) {
            var index = start
            let count = entries.count
            while true {
                let left = index * 2 + 1
                let right = left + 1
                var smallest = index
                if left < count, worse(entries[left], entries[smallest]) { smallest = left }
                if right < count, worse(entries[right], entries[smallest]) { smallest = right }
                guard smallest != index else { break }
                entries.swapAt(index, smallest)
                index = smallest
            }
        }

        func sortedItems() -> [Value] {
            entries.sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                return a.offset < b.offset
            }.map(\.item)
        }
    }

    private static func scoreExactMatch(tokens: [String], in textLower: String, original: String) -> Int {
        var score = 0
        for token in tokens {
            if textLower.hasPrefix(token) {
                score += 50
            }
            if original.contains(token) {
                score += 20
            }
        }
        score += max(0, 200 - textLower.prefix(200).count)
        return score
    }
    
    static func subsequenceScore(query: String, in textLower: String, original: String) -> Int? {
        subsequenceScore(queryScalars: Array(query.unicodeScalars), in: textLower, original: original)
    }

    static func subsequenceScore(queryScalars queryChars: [Unicode.Scalar], in textLower: String, original: String) -> Int? {
        guard !queryChars.isEmpty else { return 0 }
        var score = 0
        var queryIndex = 0
        var run = 0
        var previous: Unicode.Scalar?
        var originalIndex = original.unicodeScalars.startIndex
        var previousOriginal: Unicode.Scalar?
        for scalar in textLower.unicodeScalars {
            let currentOriginal: Unicode.Scalar?
            if originalIndex < original.unicodeScalars.endIndex {
                currentOriginal = original.unicodeScalars[originalIndex]
                original.unicodeScalars.formIndex(after: &originalIndex)
            } else {
                currentOriginal = nil
            }
            if scalar == queryChars[queryIndex] {
                run += 1
                if run > 1 { score += run * 5 }
                if previous?.properties.isAlphabetic != true { score += 15 }
                if currentOriginal?.properties.isUppercase == true, previousOriginal?.properties.isLowercase == true {
                    score += 10
                }
                queryIndex += 1
                if queryIndex == queryChars.count {
                    return score + 100 - textLower.unicodeScalars.prefix(100).count
                }
            } else {
                run = 0
            }
            previous = scalar
            previousOriginal = currentOriginal
        }
        return nil
    }
}
