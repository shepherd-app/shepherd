import Compression
import Foundation

/// Reads a vendor's checksum-verified `.tar.gz`, which may hold regular files only: a link, a folder or an unsafe name
/// refuses the whole archive.
enum HarnessTarball {
    static let expandedLimit = 1 << 30
    static let fileLimit = 5_000

    /// The archive's one program, by exactly `name`. No name in the archive becomes a path.
    static func extract(_ name: String, from archive: Data, to file: URL, limit: Int = expandedLimit) throws {
        try Data().write(to: file, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var found = false
        try read(archive, limit: limit, files: 1) { entry in
            guard !found, entry.path == name, entry.size > 0 else { throw HarnessFailure.archive }
            found = true
            return output
        }
        guard found else { throw HarnessFailure.archive }
    }

    /// The files under the archive's `folder` (which ends in a slash), into the new folder `tree`, each executable by its
    /// owner if it was in the archive. The rest are checked and left out. `bytes` and `files` are what the vendor says
    /// the whole archive holds.
    static func unpack(_ folder: String, from archive: Data, into tree: URL, bytes: Int, files: Int) throws {
        guard (1...expandedLimit).contains(bytes), (1...fileLimit).contains(files) else { throw HarnessFailure.archive }
        let manager = FileManager.default, owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try manager.createDirectory(at: tree, withIntermediateDirectories: false, attributes: owner)
        var seen = Set<String>(), total = 0, output: FileHandle?
        defer { try? output?.close() }
        try read(archive, limit: bytes, files: files) { entry in
            try output?.close()
            output = nil
            // Filesystem separators are bytes, not Swift grapheme clusters.
            let parts = entry.path.utf8.split(separator: 47, omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }),
                  !entry.path.utf8.contains(where: { $0 == 92 || $0 == 58 || $0 < 32 }),
                  seen.insert(entry.path.lowercased()).inserted else { throw HarnessFailure.archive }
            total += entry.size
            guard entry.path.hasPrefix(folder) else { return nil }
            let file = tree.appendingPathComponent(String(entry.path.dropFirst(folder.count)), isDirectory: false)
            do {
                try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: owner)
                try Data().write(to: file, options: .withoutOverwriting)
                try manager.setAttributes([.posixPermissions: entry.executable ? 0o700 : 0o600], ofItemAtPath: file.path)
                output = try FileHandle(forWritingTo: file)
            } catch {
                // A name that is a file in one place and a folder in another.
                throw HarnessFailure.archive
            }
            return output
        }
        guard total == bytes, seen.count == files else { throw HarnessFailure.archive }
    }

    private struct Entry {
        let path: String
        let size: Int
        let executable: Bool
    }

    /// `open` hears each file, and answers where its contents go: nil leaves them out.
    private static func read(_ archive: Data, limit: Int, files: Int, open: (Entry) throws -> FileHandle?) throws {
        try withoutActuallyEscaping(open) { open in
            var reader = Reader(limit: limit, files: files, open: open)
            try inflate(archive) { try reader.take($0) }
            try reader.finish()
        }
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
        /// The most the files' contents may come to, and how many there may be.
        let limit: Int
        let files: Int
        let open: (Entry) throws -> FileHandle?
        private var output: FileHandle?
        private var header = [UInt8]()
        private var remaining = 0, padding = 0, total = 0
        private var count = 0, contents = 0
        private var ended = false

        init(limit: Int, files: Int, open: @escaping (Entry) throws -> FileHandle?) {
            self.limit = limit
            self.files = files
            self.open = open
        }

        mutating func take(_ bytes: UnsafeRawBufferPointer) throws {
            // A header and padding for each file, and the padding at the end.
            total += bytes.count
            guard total <= limit + files * 2 * Self.block + (64 << 10) else { throw HarnessFailure.archive }
            var at = 0
            while at < bytes.count {
                let left = bytes.count - at
                if remaining > 0 {
                    let count = min(remaining, left)
                    try output?.write(contentsOf: Data(bytes[at..<at + count]))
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
            guard ended, remaining == 0, padding == 0, header.isEmpty else { throw HarnessFailure.archive }
        }

        private mutating func readHeader() throws {
            if header.allSatisfy({ $0 == 0 }) {
                ended = true
                return
            }
            // The checksum counts its own eight bytes as spaces.
            let sum = header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }
            guard !ended, count < files, let name = text(0, 100), let prefix = text(345, 155), text(157, 100) == "",
                  header[156] == 0 || header[156] == UInt8(ascii: "0"), number(148, 8) == sum,
                  let size = number(124, 12), (0...limit - contents).contains(size), let mode = number(100, 8) else { throw HarnessFailure.archive }
            count += 1
            contents += size
            output = try open(Entry(path: prefix.isEmpty ? name : prefix + "/" + name, size: size, executable: mode & 0o100 != 0))
            remaining = size
            padding = (Self.block - size % Self.block) % Self.block
        }

        private func text(_ start: Int, _ length: Int) -> String? {
            String(bytes: header[start..<start + length].prefix { $0 != 0 }, encoding: .utf8)
        }

        private func number(_ start: Int, _ length: Int) -> Int? {
            text(start, length).flatMap { Int($0.trimmingCharacters(in: .whitespaces), radix: 8) }
        }
    }
}
