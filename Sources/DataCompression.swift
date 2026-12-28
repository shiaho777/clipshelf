import Foundation
import Compression
import zlib

enum DataCompression {
    static func compress(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        let capacity = max(64, data.count + data.count / 8 + 64)
        var destination = [UInt8](repeating: 0, count: capacity)
        let written = data.withUnsafeBytes { source in
            compression_encode_buffer(&destination, capacity, source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZMA)
        }
        guard written > 0 else { throw DataPortError.exportFailed("LZMA compression failed") }
        return Data(destination.prefix(written))
    }

    static func decompress(_ data: Data, expectedSize: Int) throws -> Data {
        guard expectedSize >= 0 else { throw DataPortError.importFailed("Invalid uncompressed size") }
        guard expectedSize > 0 else { return Data() }
        var destination = [UInt8](repeating: 0, count: expectedSize)
        let written = data.withUnsafeBytes { source in
            compression_decode_buffer(&destination, expectedSize, source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZMA)
        }
        guard written == expectedSize else { throw DataPortError.importFailed("LZMA decompression size mismatch") }
        return Data(destination)
    }

    static func compressedSize(of data: Data) -> Int {
        (try? compress(data))?.count ?? data.count
    }
}

final class XZBlockWriter {
    private static let blockSize = 1024 * 1024
    private let file: FileHandle
    private var buffer = Data(capacity: blockSize)
    private var streamFlags = Data()
    private var records = Data()
    private var blockCount = 0

    init(_ file: FileHandle) {
        self.file = file
    }

    func write(_ data: Data) throws {
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(data.endIndex, offset + Self.blockSize - buffer.count)
            buffer.append(data[offset..<end])
            offset = end
            if buffer.count == Self.blockSize { try flushBlock() }
        }
    }

    func finish() throws {
        if !buffer.isEmpty { try flushBlock() }
        guard blockCount > 0 else { throw DataPortError.invalidArchive }
        var index = Data([0])
        index.append(Self.variableLength(blockCount))
        index.append(records)
        while !index.count.isMultiple(of: 4) { index.append(0) }
        try file.write(contentsOf: index)
        try file.write(contentsOf: Self.checksum(index))
        var footer = Self.littleEndian(UInt32(index.count / 4))
        footer.append(streamFlags)
        try file.write(contentsOf: Self.checksum(footer))
        try file.write(contentsOf: footer)
        try file.write(contentsOf: Data([0x59, 0x5a]))
    }

    private func flushBlock() throws {
        try Task.checkCancellation()
        let encoded = try DataCompression.compress(buffer)
        guard encoded.count >= 32,
              encoded.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]),
              encoded.suffix(2) == Data([0x59, 0x5a]) else { throw DataPortError.invalidArchive }
        let flags = encoded[6..<8]
        if blockCount == 0 {
            streamFlags = flags
            try file.write(contentsOf: encoded.prefix(12))
        }
        let footer = encoded.count - 12
        let backwardSize = encoded.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: footer + 4, as: UInt32.self))
        }
        let index = footer - (Int(backwardSize) + 1) * 4
        guard flags == streamFlags, index > 12, index <= footer - 8,
              encoded[index] == 0, encoded[index + 1] == 1 else { throw DataPortError.invalidArchive }
        var end = footer - 4
        while end > index + 2, encoded[end - 1] == 0 { end -= 1 }
        let record = encoded[(index + 2)..<end]
        let size = Self.variableLength(buffer.count)
        guard record.count > size.count, record.suffix(size.count) == size else {
            throw DataPortError.invalidArchive
        }
        records.append(record)
        try file.write(contentsOf: encoded[12..<index])
        blockCount += 1
        buffer.removeAll(keepingCapacity: true)
    }

    private static func variableLength(_ value: Int) -> Data {
        var result = Data()
        var remaining = value
        while remaining >= 128 {
            result.append(UInt8(remaining & 127) | 128)
            remaining >>= 7
        }
        result.append(UInt8(remaining))
        return result
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        var stored = value.littleEndian
        return withUnsafeBytes(of: &stored) { Data($0) }
    }

    private static func checksum(_ bytes: Data) -> Data {
        bytes.withUnsafeBytes {
            littleEndian(UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))))
        }
    }
}
