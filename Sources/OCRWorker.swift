import Darwin
import Foundation
import Vision

final class OCRWorker {
    static let timeout: TimeInterval = 90
    static let argument = "--clipshelf-ocr-worker"
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    let directory: URL?

    init(directory: URL?) throws {
        self.directory = directory
        if let directory { process.currentDirectoryURL = directory }
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        process.executableURL = executable
        process.arguments = [Self.argument]
        process.environment = ProcessInfo.processInfo.environment.merging(["MallocSpaceEfficient": "1"]) { value, _ in value }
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

    func recognize(_ image: OCRInput) throws -> String {
        if let location = image.directory, location != directory { throw CocoaError(.fileReadInvalidFileName) }
        let timeout = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.timeout, execute: timeout)
        defer { timeout.cancel() }
        try OCRMessage.writeImage(image, to: input.fileHandleForWriting)
        let result = try OCRMessage.read(from: output.fileHandleForReading, limit: 16 * 1024 * 1024)
        guard let text = String(data: result, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    static func run() {
        while autoreleasepool(invoking: processNext) {}
    }

    private static func processNext() -> Bool {
        do {
            let data = try OCRMessage.readImage(from: .standardInput)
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
    static let imageLimit = 128 * 1024 * 1024
    private static let fileFlag: UInt32 = 1 << 31

    static func isValidFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(UInt8(ascii: "/")) && !name.utf8.contains(0)
    }

    static func writeImage(_ input: OCRInput, to handle: FileHandle) throws {
        switch input {
        case .data(let data):
            guard data.count <= imageLimit else { throw CocoaError(.fileReadTooLarge) }
            try write(data, to: handle)
        case .file(let url):
            let name = url.lastPathComponent
            guard url.isFileURL, isValidFileName(name) else { throw CocoaError(.fileReadInvalidFileName) }
            try write(Data(name.utf8), to: handle, flag: fileFlag)
        }
    }

    static func readImage(from handle: FileHandle, directory: Int32 = AT_FDCWD) throws -> Data {
        let header = try readHeader(from: handle)
        if header & fileFlag == 0 {
            guard header <= imageLimit else { throw CocoaError(.fileReadTooLarge) }
            return try readBytes(Int(header), from: handle)
        }
        let length = Int(header & ~fileFlag)
        guard length <= MAXPATHLEN,
              let name = String(data: try readBytes(length, from: handle), encoding: .utf8),
              isValidFileName(name) else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard info.st_size <= imageLimit else { throw CocoaError(.fileReadTooLarge) }
        let count = Int(info.st_size)
        guard let bytes = mmap(nil, count, PROT_READ, MAP_PRIVATE, fd, 0), bytes != MAP_FAILED else {
            throw CocoaError(.fileReadUnknown)
        }
        return Data(bytesNoCopy: bytes, count: count, deallocator: .unmap)
    }

    static func write(_ data: Data, to handle: FileHandle, flag: UInt32 = 0) throws {
        guard let count = UInt32(exactly: data.count), count < fileFlag else { throw CocoaError(.fileWriteOutOfSpace) }
        try withUnsafeBytes(of: (count | flag).bigEndian) { try handle.write(contentsOf: $0) }
        if !data.isEmpty { try handle.write(contentsOf: data) }
    }

    static func read(from handle: FileHandle, limit: Int) throws -> Data {
        let length = try readHeader(from: handle)
        guard length <= limit else { throw CocoaError(.fileReadTooLarge) }
        return try readBytes(Int(length), from: handle)
    }

    private static func readHeader(from handle: FileHandle) throws -> UInt32 {
        try readBytes(4, from: handle).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func readBytes(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let n = Darwin.read(handle.fileDescriptor, base.advanced(by: offset), count - offset)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw CocoaError(.fileReadCorruptFile) }
                offset += n
            }
        }
        return data
    }
}
