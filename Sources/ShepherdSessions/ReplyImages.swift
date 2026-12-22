import Darwin
import Foundation
import ShepherdProtocol
import ShepherdRemote

/// The local images an agent's own reply names (Markdown "![alt](path)", "<img src>"). The host reads the paths out of the
/// saved reply, resolves them against the thread's working directory and names each picture in the snapshot
/// (`NativeThreadBlock.replyImages`); a client asks for one by that id (`NativeThreadRequest.image`) and never sends a path. An id carries the
/// file's whole SHA-256, so the bytes served are the ones the snapshot described.
///
/// Everything that touches a file here is off the server queue. A picture the host will not serve (a web address, a missing file, a link,
/// a special file, another volume, a size or type past `NativeImage`'s limits) is left unnamed, and the client keeps its chip.
enum ReplyImages {
    /// The most pictures one read of a history looks for, newest reply first.
    static let maxPerRead = 200
    private static let idPrefix = "reply|"

    // MARK: What a reply names

    /// Whether any reply here may name an image: a cheap test that lets a fold with none stay on the thread's queue.
    static func mentioned(in messages: [RPCMessage]) -> Bool {
        messages.contains { message in
            message.role == "assistant" && message.content.contains { if case .text(let text) = $0 { mayName(text) } else { false } }
        }
    }

    private static func mayName(_ text: String) -> Bool {
        text.contains("![") || text.range(of: "<img", options: .caseInsensitive) != nil
    }

    /// The image sources of `text` as the thread draws them (the clients' own parser, so an image quoted in a code fence is not one),
    /// in order, each once.
    static func sources(in text: String) -> [String] {
        guard mayName(text) else { return [] }
        var found: [String] = []
        func walk(_ blocks: [NativeMarkdownBlock]) {
            for block in blocks {
                switch block {
                case .image(_, let source): if !found.contains(source) { found.append(source) }
                case .quote(let inner), .details(_, let inner): walk(inner)
                case .list(_, _, let items): items.forEach { walk($0.children) }
                case .heading, .paragraph, .code, .rule, .table, .footnotes: break
                }
            }
        }
        walk(nativeMarkdownBlocks(text))
        return found
    }

    /// Names the pictures the replies in `rows` show. Reads files: never on the server queue.
    static func name(in rows: inout [NativeThreadMessage], directory: String) {
        var left = maxPerRead
        var folder: String??
        var read: [String: ThreadImages.Meta?] = [:]
        for index in rows.indices.reversed() where rows[index].role == "assistant" {
            var place = 0
            for blockIndex in rows[index].blocks.indices where rows[index].blocks[blockIndex].kind == .text {
                var images: [NativeReplyImage] = []
                for source in sources(in: rows[index].blocks[blockIndex].text) {
                    defer { place += 1 }
                    guard left > 0 else { break }
                    guard let path = path(source, directory: directory) else { continue }
                    let base: String? = folder ?? resolved(directory)
                    folder = .some(base)
                    let meta: ThreadImages.Meta?
                    if let known = read[path] { meta = known } else {
                        left -= 1
                        meta = load(path, directory: directory, resolvedDirectory: base)?.meta
                        read[path] = .some(meta)
                    }
                    if let meta { images.append(image(source, entryID: rows[index].entryID, place: place, meta: meta)) }
                }
                if !images.isEmpty { rows[index].blocks[blockIndex].replyImages = images }
                guard left > 0 else { return }
            }
        }
    }

    private static func image(_ source: String, entryID: String, place: Int, meta: ThreadImages.Meta) -> NativeReplyImage {
        NativeReplyImage(source: source, imageID: ThreadImages.id(entryID: idPrefix + entryID, index: place, meta: meta),
                         mimeType: meta.mimeType, width: meta.width, height: meta.height, byteCount: meta.byteCount)
    }

    /// `image` as its file is now: the same place in the same reply, with what the file holds. Nil when it no longer holds a picture.
    static func renamed(_ image: NativeReplyImage, meta: ThreadImages.Meta?) -> NativeReplyImage? {
        guard let meta, let old = ThreadImages.parse(image.imageID), old.entryID.hasPrefix(idPrefix) else { return nil }
        return Self.image(image.source, entryID: String(old.entryID.dropFirst(idPrefix.count)), place: old.index, meta: meta)
    }

    // MARK: Resolving

    /// The absolute path `source` names, read as the Mac's own prose does: a file URL, an absolute path, "~/", or a path in
    /// `directory`. Nil for a web address and any other scheme. Text only: nothing is looked up.
    static func path(_ source: String, directory: String, home: String = NSHomeDirectory()) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        var path: String
        if let url = URL(string: trimmed), let scheme = url.scheme {
            guard scheme.lowercased() == "file", ["", "localhost"].contains(url.host() ?? "") else { return nil }
            path = url.path(percentEncoded: false)
        } else {
            path = trimmed.removingPercentEncoding ?? trimmed
        }
        if path.hasPrefix("~/") { path = home + path.dropFirst() }
        if !path.hasPrefix("/") { path = directory + "/" + path }
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { return nil }
        return lexical(path)
    }

    /// `path` without ".", ".." and doubled slashes, by its text alone.
    private static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The working directory with its links followed (the person chose it, and may keep it behind one). Each step is on a local volume, by
    /// the mount table, before it is touched. Nil when it is not, or the links go round.
    static func resolved(_ directory: String) -> String? {
        var rest = lexical(directory).split(separator: "/").map(String.init)[...]
        var path = ""
        var links = 0
        while let part = rest.popFirst() {
            let next = path + "/" + part
            guard isLocal(next) else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlink(next, &buffer, buffer.count - 1)
            guard count > 0 else { path = next; continue }
            links += 1
            guard links <= 16 else { return nil }
            let target = String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let whole = lexical(target.hasPrefix("/") ? target : path + "/" + target)
            rest = (whole.split(separator: "/").map(String.init) + rest)[...]
            path = ""
        }
        return path.isEmpty ? "/" : path
    }

    /// Whether `path` is under a local mount, from the kernel's table: asking the path itself can wait on a server that went away.
    private static func isLocal(_ path: String) -> Bool {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return false }
        var mounts = Array(repeating: statfs(), count: Int(count))
        let filled = getfsstat(&mounts, Int32(mounts.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return false }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let lower = path.lowercased()
        var best: (length: Int, local: Bool) = (-1, false)
        for mount in mounts.prefix(Int(filled)) {
            let point = text(mount.f_mntonname).lowercased()
            guard point == "/" || lower == point || lower.hasPrefix(point + "/"), point.utf8.count > best.length else { continue }
            best = (point.utf8.count, mount.f_flags & UInt32(MNT_LOCAL) != 0 && text(mount.f_fstypename) != "autofs")
        }
        return best.local
    }

    // MARK: Reading

    /// The picture `source` names now, when the thread would serve it. Reads a file: never on the server queue.
    static func load(_ source: String, directory: String) -> (meta: ThreadImages.Meta, data: Data)? {
        guard let path = path(source, directory: directory) else { return nil }
        return load(path, directory: directory, resolvedDirectory: resolved(directory))
    }

    /// Opens `path` following no link anywhere in it, but for the working directory's own and macOS's /tmp, /var and /etc. Checks are on
    /// the open file, so one swapped meanwhile is not read; a pipe or device never blocks the open; a file whose bytes are in the cloud
    /// is not fetched.
    private static func load(_ path: String, directory: String, resolvedDirectory: String?) -> (meta: ThreadImages.Meta, data: Data)? {
        var path = path
        let folder = lexical(directory)
        if let resolvedDirectory, path.hasPrefix(folder + "/") { path = resolvedDirectory + path.dropFirst(folder.count) }
        for alias in ["/tmp/", "/var/", "/etc/"] where path.hasPrefix(alias) { path = "/private" + path }
        guard isLocal(path) else { return nil }
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(policy, 0)) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat(), volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, (1...off_t(NativeImage.maxBytes)).contains(info.st_size),
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let data = try? file.read(upToCount: NativeImage.maxBytes + 1) else { return nil }
        return ThreadImages.inspect(data).map { ($0, data) }
    }
}
