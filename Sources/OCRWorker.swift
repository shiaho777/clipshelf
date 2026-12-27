import Foundation
import Vision

final class OCRWorker {
    static let timeout: TimeInterval = 90
    static let argument = "--clipshelf-ocr-worker"
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init() throws {
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        process.executableURL = executable
        process.arguments = [Self.argument]
        process.standardInput = input
        process.standardOutput = output
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
    }

    func recognize(_ data: Data) throws -> String {
        let timeout = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.timeout, execute: timeout)
        defer { timeout.cancel() }
        try OCRMessage.write(data, to: input.fileHandleForWriting)
        let result = try OCRMessage.read(from: output.fileHandleForReading, limit: 16 * 1024 * 1024)
        guard let text = String(data: result, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    static func run() {
        while autoreleasepool(invoking: processNext) {}
    }

    private static func processNext() -> Bool {
        do {
            let data = try OCRMessage.read(from: .standardInput, limit: 128 * 1024 * 1024)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en", "zh-Hans", "zh-Hant"]
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(data: data, options: [:]).perform([request])
            let candidates = request.results?.compactMap { $0.topCandidates(1).first }
                .map { (string: $0.string, confidence: $0.confidence) } ?? []
            let text = OCRCandidateFilter.joinedText(from: candidates) ?? ""
            try OCRMessage.write(Data(text.utf8), to: .standardOutput)
            return true
        } catch {
            return false
        }
    }
}

enum OCRMessage {
    static func write(_ data: Data, to handle: FileHandle) throws {
        guard let count = UInt32(exactly: data.count) else { throw CocoaError(.fileWriteOutOfSpace) }
        try withUnsafeBytes(of: count.bigEndian) { try handle.write(contentsOf: $0) }
        if !data.isEmpty { try handle.write(contentsOf: data) }
    }

    static func read(from handle: FileHandle, limit: Int) throws -> Data {
        let header = try readBytes(4, from: handle)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length <= limit else { throw CocoaError(.fileReadTooLarge) }
        return try readBytes(length, from: handle)
    }

    private static func readBytes(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let block = try handle.read(upToCount: min(count - data.count, 65536)), !block.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data.append(block)
        }
        return data
    }
}
