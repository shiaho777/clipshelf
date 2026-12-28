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

    func testStartupWarmItemsRespectsLimit() {
        let items = (0..<10).map { ClipboardItem(content: "\($0)", type: .text) }
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 3).map(\.content), ["0", "1", "2"])
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 0), [])
        XCTAssertEqual(ClipboardEmbeddingPolicy.startupWarmItems(from: items, limit: 100).count, 10)
    }
}
