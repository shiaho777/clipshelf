import Foundation
import os

enum OCRInput: Sendable, Equatable {
    case data(Data)
    case file(URL)

    var directory: URL? {
        guard case .file(let url) = self else { return nil }
        return url.deletingLastPathComponent()
    }
}

protocol OCRServiceProtocol {
    func recognizeText(in input: OCRInput, completion: @escaping (String?) -> Void)
}

final class VisionOCRService: OCRServiceProtocol {
    static let shared = VisionOCRService()
    private let queue = DispatchQueue(label: "OCRService", qos: .utility, autoreleaseFrequency: .workItem)
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ClipShelf", category: "OCR")
    private var worker: OCRWorker?
    private var idleShutdown: DispatchWorkItem?

    func recognizeText(in input: OCRInput, completion: @escaping (String?) -> Void) {
        queue.async { [self] in
            idleShutdown?.cancel()
            let text: String?
            do {
                if let directory = input.directory, worker?.directory != directory {
                    worker = nil
                }
                let active = try worker ?? OCRWorker(directory: input.directory)
                worker = active
                text = try active.recognize(input)
                let shutdown = DispatchWorkItem { [weak self] in self?.worker = nil }
                idleShutdown = shutdown
                queue.asyncAfter(deadline: .now() + 1.5, execute: shutdown)
            } catch {
                worker = nil
                text = nil
                logger.error("OCR worker failed: \(error.localizedDescription)")
            }
            DispatchQueue.main.async { completion(text) }
        }
    }
}

enum OCRCandidateFilter {
    static let minimumConfidence: Float = 0.5

    static func joinedText(from candidates: [(string: String, confidence: Float)]) -> String? {
        let text = candidates
            .filter { $0.confidence >= minimumConfidence }
            .map(\.string)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension OCRServiceProtocol {
    func recognizeText(in imageData: Data) async -> String? {
        await withCheckedContinuation { continuation in
            recognizeText(in: .data(imageData)) { result in
                continuation.resume(returning: result)
            }
        }
    }
}

enum OCRTextQuality {
    private static let allowedInteriorMarks: Set<Character> = [":", "/", ".", "-", "'", "@", "_"]

    static func usableText(from ocrText: String?, minWords: Int = 3) -> String? {
        guard let text = ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        var words = 0
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            var hasLetter = false
            var digits = 0
            var clean = true
            for ch in token {
                if ch.isLetter { hasLetter = true }
                else if ch.isNumber { digits += 1 }
                else if !allowedInteriorMarks.contains(ch) { clean = false; break }
            }
            if clean && (hasLetter || digits >= 2) { words += 1 }
            if words >= minWords { return text }
        }
        return nil
    }
}
