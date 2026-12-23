import Compression
import Foundation

/// Reads the one program out of a vendor's checksum-verified `.tar.gz`. No name in the archive becomes a path: anything
/// but that one regular file, by exactly that name, refuses the whole archive.
enum HarnessTarball {
    static let expandedLimit = 1 << 30

    static func extract(_ name: String, from archive: Data, to file: URL, limit: Int = expandedLimit) throws {
        try Data().write(to: file, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var reader = Reader(name: name, limit: limit, output: output)
        try inflate(archive) { try reader.take($0) }
        try reader.finish()
    }

    /// The first gzip member: the tar must end inside it (`Reader.finish`). `COMPRESSION_ZLIB` is raw DEFLATE, without the wrapper.
    private static func inflate(_ archive: Data, _ each: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 256 << 10)
        defer { buffer.deallocate() }
        try archive.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8, bytes[3] & 0xe0 == 0 else { throw HarnessFailure.archive }
            let flags = bytes[3]
            var start = 10
            if flags & 4 != 0 { start += 2 + Int(bytes[start]) + Int(bytes[start + 1]) << 8 }
            // The original name, then a comment.
            for flag in [8, 16] as [UInt8] where flags & flag != 0 {
                while start < bytes.count, bytes[start] != 0 { start += 1 }
                start += 1
            }
            if flags & 2 != 0 { start += 2 }
            let end = bytes.count - 8
            guard start < end else { throw HarnessFailure.archive }
            let source = bytes.bindMemory(to: UInt8.self).baseAddress! + start
            var stream = compression_stream(dst_ptr: buffer.baseAddress!, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw HarnessFailure.archive
            }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = source
            stream.src_size = end - start
            while true {
                try Task.checkCancellation()
                stream.dst_ptr = buffer.baseAddress!
                stream.dst_size = buffer.count
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let count = buffer.count - stream.dst_size
                try each(UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer)[..<count]))
                if status == COMPRESSION_STATUS_END { return }
                guard status == COMPRESSION_STATUS_OK, count > 0 else { throw HarnessFailure.archive }
            }
        }
    }

    private struct Reader {
        private static let block = 512
        let name: String
        let limit: Int
        let output: FileHandle
        private var header = [UInt8]()
        private var remaining = 0, padding = 0, total = 0
        private var found = false, ended = false

        init(name: String, limit: Int, output: FileHandle) {
            self.name = name
            self.limit = limit
            self.output = output
        }

        mutating func take(_ bytes: UnsafeRawBufferPointer) throws {
            // The headers and end padding of a one-file archive are far below this allowance.
            total += bytes.count
            guard total <= limit + 64 << 10 else { throw HarnessFailure.archive }
            var at = 0
            while at < bytes.count {
                let left = bytes.count - at
                if remaining > 0 {
                    let count = min(remaining, left)
                    try output.write(contentsOf: Data(bytes[at..<at + count]))
                    remaining -= count
                    at += count
                } else if padding > 0 {
                    let count = min(padding, left)
                    padding -= count
                    at += count
                } else {
                    let count = min(Self.block - header.count, left)
                    header.append(contentsOf: bytes[at..<at + count])
                    at += count
                    if header.count == Self.block {
                        try readHeader()
                        header.removeAll(keepingCapacity: true)
                    }
                }
            }
        }

        func finish() throws {
            guard found, ended, remaining == 0, padding == 0, header.isEmpty else { throw HarnessFailure.archive }
        }

        private mutating func readHeader() throws {
            if header.allSatisfy({ $0 == 0 }) {
                ended = true
                return
            }
            // The checksum counts its own eight bytes as spaces.
            let sum = header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }
            guard !ended, !found, text(0, 100) == name, text(345, 155).isEmpty, text(157, 100).isEmpty,
                  header[156] == 0 || header[156] == UInt8(ascii: "0"), number(148, 8) == sum,
                  let size = number(124, 12), (1...limit).contains(size) else { throw HarnessFailure.archive }
            found = true
            remaining = size
            padding = (Self.block - size % Self.block) % Self.block
        }

        private func text(_ start: Int, _ length: Int) -> String {
            String(decoding: header[start..<start + length].prefix { $0 != 0 }, as: UTF8.self)
        }

        private func number(_ start: Int, _ length: Int) -> Int? {
            Int(text(start, length).trimmingCharacters(in: .whitespaces), radix: 8)
        }
    }
}
