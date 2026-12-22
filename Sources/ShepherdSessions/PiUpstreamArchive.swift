import Compression
import Foundation

/// Only called after verifying the complete compressed bytes. Never give a filesystem
/// extractor an npm pathname, mode, link, xattr or extended header. Accept just the
/// gzip + ustar subset used by the reviewed production lock.
enum PiUpstreamArchive {
    static func package(_ gzip: Data) throws -> [String: Data] {
        guard gzip.count > 18, gzip.prefix(4).elementsEqual([0x1f, 0x8b, 8, 0]) else { throw HarnessFailure.archive }
        let size = gzip.suffix(4).reversed().reduce(0) { ($0 << 8) | Int($1) }
        guard (1024...64 << 20).contains(size), size.isMultiple(of: 512) else { throw HarnessFailure.archive }
        // ISIZE is not an allocation authority. One spare byte distinguishes truncation
        // at the reviewed limit from a stream that produced the declared size exactly.
        var tar = Data(count: size + 1)
        let count = tar.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            gzip.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                                          input.bindMemory(to: UInt8.self).baseAddress! + 10, input.count - 18,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard count == size else { throw HarnessFailure.archive }
        tar.removeLast()
        return try files(tar)
    }

    static func files(_ tar: Data) throws -> [String: Data] {
        var result = [String: Data]()
        var root: Substring?, metadata: Data?
        var offset = tar.startIndex, entries = 0
        while tar.endIndex - offset >= 512 {
            try Task.checkCancellation()
            let header = tar[offset..<offset + 512]
            if header.first == 0 {
                guard metadata == nil, tar.endIndex - offset >= 1024, tar[offset...].allSatisfy({ $0 == 0 }) else {
                    throw HarnessFailure.archive
                }
                return result
            }
            entries += 1
            func field(_ start: Int, _ count: Int) -> String {
                String(decoding: header[offset + start..<offset + start + count].prefix { $0 != 0 }, as: UTF8.self)
            }
            guard entries <= 20_000, field(257, 6) == "ustar",
                  let size = Int(field(124, 12).trimmingCharacters(in: .whitespaces), radix: 8),
                  size >= 0, size <= tar.endIndex - offset - 512 else { throw HarnessFailure.archive }
            let prefix = field(345, 155)
            let name = (prefix.isEmpty ? "" : prefix + "/") + field(0, 100)
            let type = header[offset + 156]
            offset += 512
            let bytes = tar[offset..<offset + size]
            offset += (size + 511) / 512 * 512
            if type == 120 { // PAX: legacy node-tar repeats the next regular entry's path and size.
                guard metadata == nil, size <= 64 << 10 else { throw HarnessFailure.archive }
                metadata = bytes
                continue
            }
            if let pax = metadata {
                guard type == 48, let text = String(data: pax, encoding: .utf8) else { throw HarnessFailure.archive }
                for line in text.split(separator: "\n") {
                    guard let record = line.split(separator: " ", maxSplits: 1).dropFirst().first,
                          record.hasPrefix("NODETAR.") || record.hasPrefix("SCHILY.") || record.hasPrefix("uid=")
                            || record.hasPrefix("gid=") || record == "path=\(name)" || record == "size=\(size)"
                    else { throw HarnessFailure.archive }
                }
                metadata = nil
            }
            // ASCII only: slash and dot checks must agree with the filesystem, not
            // Swift grapheme boundaries. Legacy packages contain package/./dist/...
            guard name.utf8.allSatisfy({ (32...126).contains($0) && $0 != 92 && $0 != 58 }),
                  !name.hasPrefix("/"), !name.contains("//") else { throw HarnessFailure.archive }
            let parts = name.split(separator: "/")
            guard let first = parts.first, first != ".", !parts.contains(".."),
                  !parts.contains(where: { $0.lowercased() == "node_modules" }), root == nil || root == first
            else { throw HarnessFailure.archive }
            root = first
            if type == 53, size == 0 { continue } // Directory: create parents ourselves on demand.
            let path = parts.dropFirst().filter { $0 != "." }.joined(separator: "/")
            guard type == 48, !path.isEmpty, !name.hasSuffix("/"),
                  result[path].map({ $0 == bytes }) ?? true else { throw HarnessFailure.archive }
            result[path] = bytes
        }
        throw HarnessFailure.archive
    }

    /// Node ships symlinks, npm and platform headers. Ask the system xz reader for
    /// two fixed members on stdout only; no tar-controlled path is ever written.
    static func node(_ data: Data, version: String) throws -> (binary: Data, license: Data) {
        func member(_ path: String, limit: Int) throws -> Data {
            let name = "node-v\(version)-darwin-arm64/\(path)"
            let result = try BoundedCommand.run(["/usr/bin/tar", "-xOf", "-", name], environment: [:],
                                                input: data, timeout: 120, outputLimit: limit)
            guard result.status == 0, result.errors.isEmpty, !result.output.isEmpty else { throw HarnessFailure.archive }
            return result.output
        }
        let license = try member("LICENSE", limit: 4 << 20)
        let binary = try member("bin/node", limit: 192 << 20)
        guard binary.prefix(8).elementsEqual([0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1]),
              binary.range(of: Data("v\(version)\0".utf8)) != nil else { throw HarnessFailure.layout }
        return (binary, license)
    }
}
