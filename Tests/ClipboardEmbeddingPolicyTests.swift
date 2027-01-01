import XCTest
@testable import ClipShelf

final class ClipboardEmbeddingPolicyTests: XCTestCase {
    func testEligibilityFiltersImageEmptyAndSensitive() {
        XCTAssertTrue(ClipboardEmbeddingPolicy.isEligible(ClipboardItem(content: "ok", type: .text)))
        XCTAssertTrue(ClipboardEmbeddingPolicy.isEligible(ClipboardItem(content: "ok", type: .richText)))
        XCTAssertFalse(ClipboardEmbeddingPolicy.isEligible(ClipboardItem(content: "", type: .text)))
        XCTAssertFalse(ClipboardEmbeddingPolicy.isEligible(ClipboardItem(content: "x", type: .image)))
        XCTAssertFalse(ClipboardEmbeddingPolicy.isEligible(ClipboardItem(content: "secret", type: .text, isSensitive: true)))
    }

    func testRepeatedSegmentsReuseExactBytesWithOriginalWeights() {
        var segments = ClipboardEmbeddingPolicy.Segments()
        var calls = 0
        let block = String(repeating: "a", count: ClipboardEmbeddingPolicy.scalarLimit)
        let text = block + block + "尾"
        let encode: (String) -> [Float32]? = { part in
            calls += 1
            return part == block ? [1, 0] : [0, 1]
        }
        let first = segments.embedding(for: text, encode: encode)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(segments.embedding(for: text, encode: encode), first)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(first, ClipboardEmbeddingPolicy.embedding(for: text, encode: encode))
        XCTAssertEqual(calls, 5)
    }

    func testSegmentCacheIsBoundedAndRetriesUnavailableSegments() {
        var segments = ClipboardEmbeddingPolicy.Segments()
        let block = String(repeating: "x", count: 255)
        let text = (0..<80).map { block + String(UnicodeScalar(0x4e00 + $0)!) }.joined()
        XCTAssertNil(segments.embedding(for: text) { _ in nil })
        XCTAssertEqual(segments.count, 0)
        XCTAssertEqual(segments.embedding(for: text) { _ in [3] }, [3])
        XCTAssertEqual(segments.count, 64)
        var calls = 0
        _ = segments.embedding(for: text) { _ in calls += 1; return [3] }
        XCTAssertGreaterThan(calls, 0)
    }

    func testSmallDocumentIsEncodedInOnePiece() {
        let text = String(repeating: "汉", count: ClipboardEmbeddingPolicy.scalarLimit)
        var calls = 0
        let vector = ClipboardEmbeddingPolicy.embedding(for: text) { segment in
            calls += 1
            XCTAssertEqual(segment, text)
            return [1, 3]
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(vector, [1, 3])
        XCTAssertNil(ClipboardEmbeddingPolicy.embedding(for: "") { _ in
            XCTFail()
            return [0]
        })
    }

    func testLongInputKeepsEveryScalarWithBoundedModelCalls() {
        let paragraph = "列表 👨‍👩‍👧‍👦 A long paragraph of sample text.\n"
        for text in [String(repeating: paragraph, count: 700), "e" + String(repeating: "\u{301}", count: 10000)] {
            var received: [UInt8] = []
            let vector = ClipboardEmbeddingPolicy.embedding(for: text) { segment in
                XCTAssertFalse(segment.isEmpty)
                XCTAssertLessThanOrEqual(segment.unicodeScalars.count, ClipboardEmbeddingPolicy.scalarLimit)
                received.append(contentsOf: segment.utf8)
                return [2]
            }
            XCTAssertEqual(received, Array(text.utf8))
            XCTAssertEqual(vector, [2])
        }
    }

    func testEmbeddingWeightsTheTailAndExcludesUnavailableSegments() {
        let length = ClipboardEmbeddingPolicy.scalarLimit
        let text = String(repeating: "a", count: length) + String(repeating: "b", count: length)
            + String(repeating: "c", count: length / 2)
        let vector = ClipboardEmbeddingPolicy.embedding(for: text) { segment in
            if segment.first == "a" { return [1, 0] }
            if segment.first == "b" { return nil }
            return [0, 1]
        }
        XCTAssertEqual(vector, [Float32(2) / 3, Float32(1) / 3])
        XCTAssertNil(ClipboardEmbeddingPolicy.embedding(for: text) { _ in nil })
    }

    func testConcurrentDocumentAndQueryEncodingUsesStableVectors() throws {
        let service = SemanticSearchService.shared
        guard service.isAvailable else { throw XCTSkip("System embeddings unavailable") }
        let inputs = ["office", String(repeating: "An office checklist for local searches. ", count: 12)]
        let reference = try inputs.map { try XCTUnwrap(service.computeEmbedding(for: $0)) }
        DispatchQueue.concurrentPerform(iterations: 12) { iteration in
            let index = iteration % inputs.count
            let actual = service.computeEmbedding(for: inputs[index])
            XCTAssertEqual(actual?.count, reference[index].count)
            if let actual {
                let difference = zip(actual, reference[index]).map { abs($0 - $1) }.max() ?? 0
                XCTAssertLessThan(difference, 0.0001)
            }
        }
    }

    @MainActor
    func testRemovingBacklogCancelsWorkAndDoesNotRepublishOldVectors() async throws {
        guard SemanticSearchService.shared.isAvailable else { throw XCTSkip("System embeddings unavailable") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let cache = ClipboardEmbeddingCache()
        var first = ClipboardItem(content: String(repeating: "long entry ", count: 2048), type: .text)
        try store.upsertItem(first)
        cache.schedule(first, in: store)
        for i in 0..<300 {
            let entry = ClipboardItem(content: "discarded \(i)", type: .text)
            cache.schedule(entry, in: store)
            cache.schedule(entry, in: store)
        }
        XCTAssertEqual(cache.pendingCount, 301)
        cache.retainOnly([])
        XCTAssertLessThanOrEqual(cache.pendingCount, 1)
        first.content = "updated text"
        try store.upsertItem(first)
        cache.schedule(first, in: store)
        for _ in 0..<300 where cache.pendingCount != 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cache.pendingCount, 0)
        XCTAssertEqual(Set(cache.vectors.keys), [first.id])
        XCTAssertEqual(cache.vectors[first.id]?.withValues { Array($0) }, store.loadEmbeddings()[first.id])
        cache.remove([first.id])
        XCTAssertTrue(cache.vectors.isEmpty)
    }

    func testMappedVectorsRetainExactFloatBitsAcrossSlicesAndOwners() throws {
        let values = [511, 512, 768].map { count in
            (0..<count).map { Float32($0 - 256) / Float32(count) }
        }
        let mapped = try XCTUnwrap(ClipboardVector.mappedBatch(values.map(ClipboardVector.init)))
        XCTAssertEqual(mapped.count, values.count)
        for (stored, expected) in zip(mapped, values) {
            XCTAssertTrue(stored.isMapped)
            XCTAssertEqual(stored.withValues { $0.map(\.bitPattern) }, expected.map(\.bitPattern))
        }
        XCTAssertNil(ClipboardVector.mappedBatch([ClipboardVector([])]))
    }

    @MainActor
    func testCompactingVectorsPreservesSearchAndCannotRestoreRemovedEntries() async throws {
        let service = SemanticSearchService.shared
        guard let sample = service.computeEmbedding(for: "study plans") else {
            throw XCTSkip("System embeddings unavailable")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(storageDirectory: directory)
        let rows = (0..<130).map { ClipboardItem(content: "memo \($0)") }
        try store.saveItems(rows)
        for (i, row) in rows.enumerated() {
            var vector = sample
            vector[0] += Float32(i) * 0.02
            XCTAssertTrue(store.saveEmbedding(vector, for: row.id))
        }
        let cache = ClipboardEmbeddingCache()
        cache.warm(rows, in: store)
        let index = ClipboardHistoryIndex()
        index.rebuild(from: rows)
        let lookup = index.lookup(in: rows)
        let previous = cache.vectors
        let removed = rows[129].id
        cache.compactIfNeeded()
        cache.remove([removed])
        for _ in 0..<100 where !cache.vectors.values.allSatisfy(\.isMapped) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cache.vectors.count, 129)
        XCTAssertTrue(cache.vectors.values.allSatisfy(\.isMapped))
        XCTAssertNil(cache.vectors[removed])
        let expected = service.semanticSearch(query: "study plans", embeddings: previous.filter { $0.key != removed }, itemByID: lookup)
        let actual = service.semanticSearch(query: "study plans", embeddings: cache.vectors, itemByID: lookup)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(actual, expected)
        cache.remove(Set(rows.map(\.id)))
        XCTAssertTrue(cache.vectors.isEmpty)
        XCTAssertEqual(previous[rows[0].id]?.withValues { Array($0) }, sample)
    }

    func testStartupWarmItemsRespectsLimit() {
        let items = (0..<10).map { ClipboardItem(content: "\($0)", type: .text) }
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 3).map(\.content), ["0", "1", "2"])
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 0), [])
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 100).count, 10)
    }
}
