import Foundation

enum FuzzySearch {
    static func matchedIndices(query: String, in text: String) -> Set<Int>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let queryLower = trimmed.lowercased()
        let tokens = queryLower.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return nil }
        let textLower = String(text.prefix(512)).lowercased()
        let textScalars = Array(textLower.unicodeScalars)

        let allTokensExact = tokens.allSatisfy { textLower.contains($0) }
        if allTokensExact {
            var indices = Set<Int>()
            for token in tokens {
                if let range = textLower.range(of: token) {
                    let startInt = textLower.distance(from: textLower.startIndex, to: range.lowerBound)
                    let endInt = textLower.distance(from: textLower.startIndex, to: range.upperBound)
                    for i in startInt..<endInt { indices.insert(i) }
                }
            }
            return indices
        }

        var allIndices = Set<Int>()
        for token in tokens {
            guard let tokenIndices = subsequenceIndices(query: token, textScalars: textScalars) else {
                return nil
            }
            allIndices.formUnion(tokenIndices)
        }
        return allIndices
    }

    private static func subsequenceIndices(query: String, textScalars: [Unicode.Scalar]) -> Set<Int>? {
        let queryChars = Array(query.unicodeScalars)
        let textChars = textScalars
        guard !queryChars.isEmpty else { return Set() }
        guard textChars.count >= queryChars.count else { return nil }

        var indices = Set<Int>()
        var queryIndex = 0
        for (textIndex, textChar) in textChars.enumerated() {
            guard queryIndex < queryChars.count else { break }
            if textChar == queryChars[queryIndex] {
                indices.insert(textIndex)
                queryIndex += 1
            }
        }
        guard queryIndex == queryChars.count else { return nil }
        return indices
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
        private let limit: Int?
        private var heap: ScoreHeap<Value>
        private var matches = 0

        init(parsed: ParsedQuery, limit: Int?) {
            self.parsed = parsed
            self.scalars = parsed.textTokens.map { Array($0.unicodeScalars) }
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
            if let app = parsed.appFilter,
               item.sourceBundleID?.lowercased().contains(app) != true,
               item.sourceAppName?.lowercased().contains(app) != true { return }
            let score: Int
            if parsed.hasTextQuery {
                let original = item.type == .image ? (item.ocrText ?? "") : item.content
                let lower = original.lowercased()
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
