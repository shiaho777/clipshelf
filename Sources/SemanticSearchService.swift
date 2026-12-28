import Foundation
import NaturalLanguage
import Accelerate
import os

final class SemanticSearchService {
    static let shared = SemanticSearchService()

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf",
                                category: "SemanticSearch")
    private static let queue = DispatchQueue(label: "SemanticSearch.embedding", qos: .utility)

    private let modelLock = NSLock()
    private let sentenceModel: NLEmbedding?
    private static let wordModel = NLEmbedding.wordEmbedding(for: .english)
    private let dimension: Int

    private let queryEmbeddingCache = NSCache<NSString, QueryVectorBox>()

    var isAvailable: Bool { sentenceModel != nil || Self.wordModel != nil }

    static func isLikelyEnglishQuery(_ query: String) -> Bool {
        var letters = 0
        var asciiLetters = 0
        for scalar in query.unicodeScalars where CharacterSet.letters.contains(scalar) {
            letters += 1
            if scalar.isASCII { asciiLetters += 1 }
        }
        return letters > 0 && Double(asciiLetters) / Double(letters) >= 0.8
    }

    private final class QueryVectorBox {
        let vector: [Float32]
        init(_ vector: [Float32]) { self.vector = vector }
    }

    private init() {
        queryEmbeddingCache.countLimit = 32
        queryEmbeddingCache.totalCostLimit = 128 * 1024
        sentenceModel = NLEmbedding.sentenceEmbedding(for: .english)
        dimension = sentenceModel?.dimension ?? Self.wordModel?.dimension ?? 0
    }

    func computeEmbedding(for text: String) -> [Float32]? {
        guard dimension > 0 else { return nil }
        return ClipboardEmbeddingPolicy.embedding(for: text, encode: encodeSegment)
    }

    private func encodeSegment(_ text: String) -> [Float32]? {
        modelLock.lock()
        defer { modelLock.unlock() }
        guard !Task.isCancelled else { return nil }

        if let model = sentenceModel,
           let vector = model.vector(for: text) {
            return vector.map { Float32($0) }
        }

        if let model = Self.wordModel {
            return averageWordEmbedding(text: text, model: model)
        }
        return nil
    }

    static func scheduleEmbeddingBatch(
        _ candidates: [(id: UUID, content: ClipboardText)],
        store: SQLiteHistoryStore,
        onNewEmbeddings: @escaping ([UUID: [Float32]]) -> Void
    ) {
        guard !candidates.isEmpty else { return }
        queue.async {
            let service = SemanticSearchService.shared
            guard service.isAvailable else { return }
            var fresh: [UUID: [Float32]] = [:]
            for item in candidates {
                guard let vector = autoreleasepool(invoking: { service.computeEmbedding(for: item.content.value) }) else { continue }
                store.saveEmbedding(vector, for: item.id)
                fresh[item.id] = vector
                if fresh.count == 32 {
                    DispatchQueue.main.async { [fresh] in onNewEmbeddings(fresh) }
                    fresh.removeAll()
                }
            }
            if !fresh.isEmpty {
                DispatchQueue.main.async { [fresh] in onNewEmbeddings(fresh) }
            }
        }
    }

    func semanticSearch(query: String,
                        embeddings: [UUID: [Float32]],
                        itemByID: [UUID: ClipboardItem],
                        limit: Int = 20) -> [ClipboardItem] {
        guard isAvailable, !query.isEmpty, !embeddings.isEmpty else { return [] }

        guard let queryVec = cachedQueryEmbedding(for: query) else { return [] }
        let queryNorm = l2Norm(queryVec)
        guard queryNorm > 1e-6 else { return [] }

        var scored: [(item: ClipboardItem, score: Float32)] = []

        for (id, vec) in embeddings {
            guard let item = itemByID[id] else { continue }
            guard vec.count == queryVec.count else { continue }
            let score = cosineSimilarity(queryVec, queryNorm, vec)
            if score > 0.35 { scored.append((item, score)) }
        }

        return scored
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map { $0.item }
    }

    private func cachedQueryEmbedding(for query: String) -> [Float32]? {
        guard query.utf8.count <= 1024 else { return computeEmbedding(for: query) }
        let key = query as NSString
        if let boxed = queryEmbeddingCache.object(forKey: key) {
            return boxed.vector
        }
        guard let vector = computeEmbedding(for: query) else { return nil }
        queryEmbeddingCache.setObject(QueryVectorBox(vector), forKey: key, cost: vector.count * MemoryLayout<Float32>.size)
        return vector
    }

    static func float32ArrayToData(_ vector: [Float32]) -> Data {
        vector.withUnsafeBufferPointer { buffer in
            Data(buffer: buffer)
        }
    }

    static func dataToFloat32Array(_ data: Data) -> [Float32] {
        data.withUnsafeBytes { buffer in
            Array(buffer.bindMemory(to: Float32.self))
        }
    }

    private func averageWordEmbedding(text: String, model: NLEmbedding) -> [Float32]? {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var sum = [Double](repeating: 0, count: model.dimension)
        var count = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = String(text[range]).lowercased()
            if let vec = model.vector(for: token) {
                for i in 0..<min(vec.count, sum.count) { sum[i] += vec[i] }
                count += 1
            }
            return true
        }
        guard count > 0 else { return nil }
        let scale = 1.0 / Double(count)
        return sum.map { Float32($0 * scale) }
    }

    private func l2Norm(_ v: [Float32]) -> Float32 {
        var result: Float32 = 0
        vDSP_svesq(v, 1, &result, vDSP_Length(v.count))
        return sqrt(result)
    }

    private func cosineSimilarity(_ a: [Float32], _ aNorm: Float32,
                                  _ b: [Float32]) -> Float32 {
        var dot: Float32 = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        let bNorm = l2Norm(b)
        let denom = aNorm * bNorm
        return denom > 1e-6 ? dot / denom : 0
    }
}
