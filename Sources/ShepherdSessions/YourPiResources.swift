import Darwin
import Foundation

/// A kind of file kept in Shepherd's own pi home (brought over long ago, Shepherd's own now):
/// Shepherd's pi reads each only there.
public enum YourPiResourceKind: String, Codable, CaseIterable, Sendable {
    /// The global context file pi picks (`AGENTS.override.md`, `AGENTS.md`, … `CLAUDE.md`), and
    /// `SYSTEM.md` and `APPEND_SYSTEM.md`.
    case instructions
    case skills
    case prompts
    case themes
    /// Code: copied, and switched off until the user opts each one in.
    case extensions
}

/// One thing of the user's pi, copied or to be copied into Shepherd's home: what pi calls it,
/// where it came from, and where its copy lives.
public struct YourPiCopy: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var kind: YourPiResourceKind
    /// What pi calls it: the file's name for instructions ("AGENTS.md"), the skill's folder, the
    /// prompt's or theme's file name without its extension, the extension's file, folder or package.
    public var name: String
    /// Where it came from, as the user's pi names it: a path, or a package's source.
    public var source: String
    /// Its copy, relative to Shepherd's home ("skills/pdf", "your-extensions/npm/node_modules/x").
    public var destination: String
    /// An extension's files pi loads, relative to `destination` ("" is `destination` itself).
    public var entries: [String]?

    public init(kind: YourPiResourceKind, name: String, source: String, destination: String, entries: [String]? = nil) {
        self.kind = kind
        self.name = name
        self.source = source
        self.destination = destination
        self.entries = entries
    }

    public var id: String { destination }
}

/// Where Shepherd keeps the user's extensions in its home: a folder pi never discovers on its
/// own (its own is `extensions/`), so a copy loads only once it is switched on, by its absolute
/// path in the home's settings.json `extensions`.
public enum YourPiExtensionsFolder {
    public static let name = "your-extensions"
}

/// What the user's pi reads, found as pi finds it, and copied as plain files (`YourPiTree`).
/// Nothing here runs pi's code or writes the user's folders.

/// Helpers for the extensions kept in Shepherd's home: which files pi loads from an extension
/// or package folder, and safe names for its copies. Nothing here reads standalone pi.
enum YourPiResources {
    /// The files pi loads from a package: its manifest's `pi.extensions`, else its `index.ts` or
    /// `index.js`, else what its `extensions/` folder holds. Relative to the package.
    static func packageExtensionEntries(_ directory: URL) -> [String] {
        if let entries = extensionEntries(directory), !entries.isEmpty { return entries }
        let convention = directory.appendingPathComponent("extensions", isDirectory: true)
        guard isDirectory(convention.path) else { return [] }
        return (extensionEntries(convention, discovering: true) ?? []).map { $0.isEmpty ? "extensions" : "extensions/\($0)" }
    }

    /// The files pi loads from an extension folder, relative to it: its package.json's
    /// `pi.extensions`, else `index.ts`, else `index.js`. With `discovering`, a folder with none
    /// of those gives its top-level `.ts`/`.js` files and its subfolders that have one (as pi
    /// reads a folder named in settings). Nil when it has none.
    static func extensionEntries(_ directory: URL, discovering: Bool = false) -> [String]? {
        if let manifest = piManifest(directory), let paths = manifest["extensions"] as? [Any] {
            // An entry that leads out of the package ("../x", "a/../../x") would load a file
            // beside the copy, or outside Shepherd's home: it is left out.
            let root = directory.standardizedFileURL.path
            let entries = paths.compactMap { $0 as? String }.filter { !$0.isEmpty }
                .map { (($0 as NSString).standardizingPath as String) }
                .filter { entry in
                    let resolved = directory.appendingPathComponent(entry).standardizedFileURL.path
                    return PiHome.isInside(resolved, root) && resolved != root && FileManager.default.fileExists(atPath: resolved)
                }
                .map { String(directory.appendingPathComponent($0).standardizedFileURL.path.dropFirst(root.count + 1)) }
            var seen: Set<String> = []
            let unique = entries.filter { seen.insert($0).inserted }
            if !unique.isEmpty { return unique }
        }
        for index in ["index.ts", "index.js"] where isFile(directory.appendingPathComponent(index).path) { return [index] }
        guard discovering else { return nil }
        var entries: [String] = []
        for name in children(directory) {
            let url = directory.appendingPathComponent(name)
            if isFile(url.path) {
                if name.hasSuffix(".ts") || name.hasSuffix(".js") { entries.append(name) }
            } else if let inner = extensionEntries(url) {
                entries += inner.map { "\(name)/\($0)" }
            }
        }
        return entries.isEmpty ? nil : entries
    }

    static func piManifest(_ directory: URL) -> [String: Any]? {
        guard let data = try? YourPiFiles.read(directory.appendingPathComponent("package.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["pi"] as? [String: Any]
    }

    /// The dependencies npm hoisted beside `package` into `npmRoot`, and theirs, each once: those

    /// a copy of theirs would never load: an extension's peer dependency on pi is left behind,
    /// with everything npm installed for it.
    static func providedByPi(_ name: String) -> Bool {
        ["@earendil-works/pi-", "@mariozechner/pi-"].contains { name.hasPrefix($0) }
            || ["typebox", "@sinclair/typebox"].contains(name)
    }

    // MARK: Skills in a folder

    /// The skills under `root`, as pi finds them: `root` itself when it holds a SKILL.md (or is
    /// one `.md` file); else, in pi's own folders, each top-level `.md` file (never in


    /// A folder's visible entries, sorted; none when it isn't one.
    static func children(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "node_modules" }.sorted()
    }

    /// A regular file, or a link to one.
    static func isFile(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// One path component as a folder or file name in the home: no separators, never hidden.
    static func safeName(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\0", with: "")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        return cleaned
    }

    /// A relative path of safe components (`@scope/name`, `host/owner/repo`).
    static func safePath(_ path: String) -> String {
        path.split(separator: "/").map { safeName(String($0)) }.filter { !$0.isEmpty }.joined(separator: "/")
    }
}

/// Copies a file or a folder into Shepherd's home as plain, private files: a link is followed
/// and its target's bytes copied (a link that leads nowhere, or back up its own folder, is left
/// out), so the copy holds no link to anything outside; FIFOs, sockets and devices are never
/// opened, and `.git` folders are left out. A copy lands whole or not at all: it is written
/// beside the home's staging folder, then renamed into place.
enum YourPiTree {
    struct Limits: Equatable, Sendable {
        var bytes: Int
        var files: Int
    }

    /// A skill: its instructions and whatever scripts it carries.
    static let skillLimits = Limits(bytes: 64 << 20, files: 5_000)
    /// One instructions, prompt or theme file.
    static let fileLimits = Limits(bytes: YourPiFiles.maxBytes, files: 1)
    /// An extension, with its `node_modules`.
    static let extensionLimits = Limits(bytes: 512 << 20, files: 100_000)

    struct Result: Equatable {
        var files = 0
        var folders = 0
        var bytes = 0
        /// Paths inside it that were left out (a broken link, a loop, a FIFO), relative.
        var leftOut: [String] = []
    }

    /// Copies `source` to `destination` (replacing what is there once the copy is whole), with
    /// `staging` (inside the home) for the copy under way. A single file is written as
    /// `fileName` inside `destination` when that is set (a single-file skill's `SKILL.md`).
    @discardableResult
    static func copy(_ source: URL, to destination: URL, staging: URL, limits: Limits, fileName: String? = nil) throws -> Result {
        let files = FileManager.default
        try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = staging.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: temporary) }
        var result = Result()
        var info = stat()
        guard stat(source.path, &info) == 0 else { throw YourPiFileError("\(source.lastPathComponent) isn't there") }
        if let fileName {
            try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            try copyFile(source.path, to: temporary.appendingPathComponent(fileName).path, limits: limits, result: &result)
        } else if (info.st_mode & S_IFMT) == S_IFDIR {
            try copyFolder(source.path, to: temporary.path, relative: "", ancestors: [Identity(info)], root: PiHome.canonical(source.path),
                           limits: limits, result: &result)
        } else {
            try copyFile(source.path, to: temporary.path, limits: limits, result: &result)
        }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try place(temporary, at: destination, staging: staging)
        return result
    }

    /// Moves `new` to `destination`, replacing what is there only once `new` is in place.
    static func place(_ new: URL, at destination: URL, staging: URL) throws {
        let files = FileManager.default
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            let old = staging.appendingPathComponent("old-\(UUID().uuidString)")
            guard rename(destination.path, old.path) == 0 else {
                throw YourPiFileError("Shepherd couldn't replace \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            defer { try? files.removeItem(at: old) }
            guard rename(new.path, destination.path) == 0 else {
                let reason = String(cString: strerror(errno))
                _ = rename(old.path, destination.path)
                throw YourPiFileError("Shepherd couldn't write \(destination.lastPathComponent): \(reason)")
            }
        } else if rename(new.path, destination.path) != 0 {
            throw YourPiFileError("Shepherd couldn't write \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    private struct Identity: Hashable {
        let device: Int32
        let inode: UInt64
        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private static func copyFolder(_ source: String, to destination: String, relative: String, ancestors: Set<Identity>, root: String,
                                   limits: Limits, result: inout Result) throws {
        result.folders += 1
        // As many folders as files: a tree of empty folders is as big a copy.
        guard result.folders <= limits.files else { throw YourPiFileError("it has more than \(limits.files) folders") }
        guard mkdir(destination, 0o755) == 0 else { throw YourPiFileError("Shepherd couldn't copy \(relative.isEmpty ? "a folder" : relative)") }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: source).sorted() } catch {
            throw YourPiFileError("\((source as NSString).lastPathComponent) couldn't be read")
        }
        for name in names where name != ".git" {
            let path = source + "/" + name
            let inner = relative.isEmpty ? name : relative + "/" + name
            var info = stat()
            // A link is followed; one that leads nowhere is left out.
            guard stat(path, &info) == 0 else { result.leftOut.append(inner); continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let identity = Identity(info)
                // A link back up its own folder would copy forever, and one to a folder above the
                // copy (`/`, the home folder) would copy the disk.
                var link = stat()
                guard !ancestors.contains(identity),
                      !(lstat(path, &link) == 0 && (link.st_mode & S_IFMT) == S_IFLNK && PiHome.isInside(root, PiHome.canonical(path))) else {
                    result.leftOut.append(inner)
                    continue
                }
                try copyFolder(path, to: destination + "/" + name, relative: inner, ancestors: ancestors.union([identity]), root: root,
                               limits: limits, result: &result)
            case S_IFREG:
                try copyFile(path, to: destination + "/" + name, limits: limits, result: &result)
            default:
                result.leftOut.append(inner)
            }
        }
    }

    /// Copies one file's bytes, opened without blocking and checked on its descriptor, with the
    /// execute bit kept and nothing else of its mode.
    private static func copyFile(_ source: String, to destination: String, limits: Limits, result: inout Result) throws {
        let name = (source as NSString).lastPathComponent
        let input = open(source, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw YourPiFileError("\(name) couldn't be read") }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw YourPiFileError("\(name) isn't a file") }
        result.files += 1
        guard result.files <= limits.files else { throw YourPiFileError("it has more than \(limits.files) files") }
        guard result.bytes + Int(info.st_size) <= limits.bytes else { throw YourPiFileError("it's larger than \(limits.bytes >> 20) MB") }
        let mode: mode_t = info.st_mode & 0o111 != 0 ? 0o755 : 0o644
        let output = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard output >= 0 else { throw YourPiFileError("Shepherd couldn't copy \(name)") }
        defer { close(output) }
        var buffer = [UInt8](repeating: 0, count: 256 << 10)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw YourPiFileError("\(name) couldn't be read")
            }
            if count == 0 { break }
            result.bytes += count
            // It grew after the check.
            guard result.bytes <= limits.bytes else { throw YourPiFileError("it's larger than \(limits.bytes >> 20) MB") }
            var written = 0
            while written < count {
                let wrote = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + written, count - written) }
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw YourPiFileError("Shepherd couldn't copy \(name)")
                }
                written += wrote
            }
        }
        fchmod(output, mode)
    }
}
