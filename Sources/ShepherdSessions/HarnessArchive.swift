import Compression
import CryptoKit
import Foundation
import Security
import Synchronization

extension ClaudeRelease {
    func verify(_ executable: URL) throws {
        let data = try Data(contentsOf: executable, options: .mappedIfSafe)
        guard data.count == bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw HarnessFailure.claudeDigest
        }
        try Self.verifySigner(executable)
    }

    /// Developer ID Application, Anthropic's team *and* CLI identifier (not Claude Desktop).
    /// https://code.claude.com/docs/en/setup#binary-integrity-and-code-signing
    /// A checked binary, by path and file identity: checking the 340 MB CLI's signature takes a
    /// couple of seconds and ran on every thread start, sign-in check and turn.
    private static let verified = Mutex<Set<String>>([])

    static func verifySigner(_ executable: URL) throws {
        var info = stat()
        let key = lstat(executable.path, &info) == 0
            ? "\(executable.standardizedFileURL.path)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
            : nil
        if let key, verified.withLock({ $0.contains(key) }) { return }
        try checkSigner(executable)
        if let key { verified.withLock { _ = $0.insert(key) } }
    }

    private static func checkSigner(_ executable: URL) throws {
        let identity = """
        anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "Q6L2SF6YDW" and identifier "com.anthropic.claude-code"
        """
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(identity as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw HarnessFailure.claudeSignature
        }
    }
}

/// Only for signed, digest-checked test releases. Accept ordinary ZIP32 from ditto, zip or
/// zipfile. Check both sets of names before invoking ditto, not just the resulting tree.
enum HarnessArchive {
    static func unpack(_ data: Data, release: HarnessRelease, into staging: URL) throws -> URL {
        guard data.count == release.bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha256.lowercased()
        else { throw HarnessFailure.digest }
        try validate(data)
        let archive = staging.appendingPathComponent("release.zip")
        let tree = staging.appendingPathComponent("runtime", isDirectory: true)
        try data.write(to: archive, options: .withoutOverwriting)
        let result = try BoundedCommand.run(["/usr/bin/ditto", "-x", "-k", "--norsrc", "--noacl", "--noextattr",
                                             archive.path, tree.path], environment: [:], timeout: 120, outputLimit: 65536)
        guard result.status == 0 else { throw HarnessFailure.archive }
        try checkTree(tree)
        return tree
    }

    private static let expandedLimit = 1 << 30
    private static let entryLimit = 50_000

    private static func checkTree(_ tree: URL) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var failed = false
        guard let files = FileManager.default.enumerator(at: tree, includingPropertiesForKeys: Array(keys),
                                                        errorHandler: { _, _ in failed = true; return false })
        else { throw HarnessFailure.layout }
        var total = 0, count = 0
        for case let url as URL in files {
            let values = try url.resourceValues(forKeys: keys)
            count += 1
            guard count <= entryLimit, values.isSymbolicLink == false else { throw HarnessFailure.layout }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, let size = values.fileSize, size <= expandedLimit - total else {
                throw HarnessFailure.layout
            }
            total += size
        }
        if failed { throw HarnessFailure.layout }
    }

    // Check actual output, not only declared sizes, before ditto can write to disk. ZIP
    // method 8 and Apple's COMPRESSION_ZLIB both use raw DEFLATE, without a zlib wrapper.
    private static func checkDeflate(_ input: UnsafeRawBufferPointer, size: Int, buffer: UnsafeMutableBufferPointer<UInt8>) throws {
        let source = input.bindMemory(to: UInt8.self).baseAddress!
        var stream = compression_stream(dst_ptr: buffer.baseAddress!, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw HarnessFailure.archive
        }
        defer { compression_stream_destroy(&stream) }
        stream.src_ptr = source
        stream.src_size = input.count
        var remaining = size
        while true {
            try Task.checkCancellation()
            stream.dst_ptr = buffer.baseAddress!
            stream.dst_size = buffer.count
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            remaining -= buffer.count - stream.dst_size
            if status == COMPRESSION_STATUS_END, remaining == 0, stream.src_size == 0 { return }
            guard status == COMPRESSION_STATUS_OK, remaining >= 0, stream.dst_size < buffer.count else {
                throw HarnessFailure.archive
            }
        }
    }

    static func validate(_ data: Data) throws {
        let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 64 << 10)
        defer { buffer.deallocate() }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func word(_ offset: Int) -> Int { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))) }
            func long(_ offset: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
            // No alternate names, paths or links in extra fields. Allow only Unix timestamps and IDs.
            func safeExtra(_ start: Int, _ end: Int) -> Bool {
                var at = start
                while at + 4 <= end {
                    guard [0x5455, 0x5855, 0x7875, 0x7855].contains(word(at)) else { return false }
                    at += 4 + word(at + 2)
                }
                return at == end
            }
            let end = bytes.count - 22
            guard end >= 0, long(end) == 0x06054b50, long(end + 4) == 0, word(end + 20) == 0,
                  word(end + 8) == word(end + 10), (1...entryLimit).contains(word(end + 10)) else { throw HarnessFailure.archive }
            let directory = long(end + 16)
            guard directory + long(end + 12) == end else { throw HarnessFailure.archive }
            var central = directory, local = 0, expanded = 0
            var paths = Set<String>()
            for _ in 0..<word(end + 10) {
                guard central + 46 <= end, long(central) == 0x02014b50,
                      local + 30 <= directory, long(local) == 0x04034b50, long(central + 42) == local else {
                    throw HarnessFailure.archive
                }
                let flags = word(central + 8), method = word(central + 10), mode = word(central + 40)
                let compressed = long(central + 20), size = long(central + 24)
                let length = word(central + 28), name = central + 46, localName = local + 30
                let extraEnd = name + length + word(central + 30), content = localName + length + word(local + 28)
                guard flags & ~0x080e == 0, flags == word(local + 6), [0, 8].contains(method), method == word(local + 8),
                      [0, 0o040000, 0o100000].contains(mode & 0o170000), mode & 0o7000 == 0,
                      length <= 1024, length == word(local + 26), extraEnd <= end, content + compressed <= directory,
                      safeExtra(name + length, extraEnd), safeExtra(localName + length, content),
                      bytes[name..<name + length].elementsEqual(bytes[localName..<localName + length]),
                      let path = String(bytes: bytes[name..<name + length], encoding: .utf8),
                      !path.utf8.contains(where: { $0 == 92 || $0 == 58 || $0 < 32 }), size <= expandedLimit - expanded
                else { throw HarnessFailure.archive }
                // Filesystem separators are bytes, not Swift grapheme clusters.
                let item = path.hasSuffix("/") ? String(path.dropLast()) : path
                let components = item.utf8.split(separator: 47, omittingEmptySubsequences: false)
                guard item.hasPrefix("Helpers/") || item.hasPrefix("Resources/") || item == "Helpers" || item == "Resources",
                      components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }),
                      paths.insert(item.lowercased()).inserted else { throw HarnessFailure.archive }
                if method == 8 {
                    guard compressed > 0 else { throw HarnessFailure.archive }
                    try checkDeflate(UnsafeRawBufferPointer(rebasing: bytes[content..<content + compressed]), size: size, buffer: buffer)
                } else if size != compressed { throw HarnessFailure.archive }
                let descriptor = flags & 8 != 0
                let metadata = descriptor ? content + compressed + 4 : local + 14
                guard metadata + 12 <= directory, !descriptor || long(metadata - 4) == 0x08074b50,
                      long(metadata) == long(central + 16), long(metadata + 4) == compressed, long(metadata + 8) == size
                else { throw HarnessFailure.archive }
                expanded += size
                central = extraEnd + word(central + 32)
                local = content + compressed + (descriptor ? 16 : 0)
            }
            guard central == end, local == directory else { throw HarnessFailure.archive }
        }
    }
}
