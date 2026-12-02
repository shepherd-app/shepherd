import Darwin
import Foundation

/// Every path a capture reads, writes or deletes goes through here (docs/plans/screen-capture.md ›
/// What gets kept). A capture folder is a real directory (never a symlink) named `<id>.capture`,
/// directly inside a captures folder, compared by canonical path. Its files are fixed names inside
/// it, each component checked not to be a symlink. Writes go to a fresh temporary file opened with
/// `O_NOFOLLOW | O_EXCL`, then `rename(2)`, which replaces a symlink at the destination instead of
/// following it. A capture's own text (`capture.json`, a thread's message) never names a path.
enum CapturePaths {
    struct Refused: LocalizedError, Equatable {
        var why: String
        var errorDescription: String? { why }
    }

    /// What is at `url` itself, without following a final symlink.
    enum Kind: Equatable { case missing, file, directory, symlink, other }

    static func kind(_ url: URL) -> Kind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    /// The path with every symlink in it resolved (`realpath(3)`); nil when it doesn't exist.
    static func canonical(_ url: URL) -> URL? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    /// One safe path component: not empty, not `.` or `..`, no slash or NUL.
    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Where a capture folder may live.
    enum Parent: Equatable {
        /// Directly inside `root` (canonical paths compared).
        case root
        /// Directly inside `root` or any folder of the same name: another edition's or another
        /// support folder's captures, for an agent whose shell lacks `SHEPHERD_SUPPORT_DIR`.
        case anyCapturesFolder
    }

    /// `url` as a capture folder: a real `<id>.capture` directory (the last component not a
    /// symlink) whose canonical parent passes `parent`, holding a real `capture.json` when
    /// `finished`. Returns its canonical path.
    static func folder(_ url: URL, root: URL, parent: Parent = .root, finished: Bool = true) throws -> URL {
        let given = url.standardizedFileURL
        guard given.pathExtension == "capture", isComponent(given.lastPathComponent) else {
            throw Refused(why: "isn't a capture folder")
        }
        switch kind(given) {
        case .directory: break
        case .symlink: throw Refused(why: "is a symlink, not a capture folder")
        case .missing: throw Refused(why: "doesn't exist")
        default: throw Refused(why: "isn't a folder")
        }
        guard let folder = canonical(given) else { throw Refused(why: "doesn't exist") }
        let container = folder.deletingLastPathComponent()
        let base = canonical(root)
        let inRoot = base.map { container.path == $0.path } ?? false
        let alike = parent == .anyCapturesFolder && container.lastPathComponent == root.standardizedFileURL.lastPathComponent
        guard inRoot || alike else { throw Refused(why: "isn't in a captures folder") }
        if finished { _ = try file(CaptureStore.manifestFile, in: folder) }
        return folder
    }

    /// A file at `components` inside a checked capture `folder`: each component safe and none of
    /// them a symlink; the last one a regular file. Throws when it is missing or anything else.
    static func file(_ components: String..., in folder: URL) throws -> URL {
        try file(components, in: folder)
    }

    static func file(_ components: [String], in folder: URL) throws -> URL {
        guard !components.isEmpty, components.allSatisfy(isComponent) else { throw Refused(why: "isn't a file of the capture") }
        var url = folder
        for (index, component) in components.enumerated() {
            url.appendPathComponent(component)
            let found = kind(url)
            if index < components.count - 1 {
                guard found == .directory else { throw Refused(why: "\(components.joined(separator: "/")) isn't in the capture") }
            } else {
                guard found == .file else {
                    throw Refused(why: found == .missing ? "\(component) is missing" : "\(component) isn't a plain file")
                }
            }
        }
        return url
    }

    /// `name` inside `folder` as a directory to write into, made when missing; refused when it is
    /// a symlink or anything but a directory.
    static func directory(_ name: String, in folder: URL) throws -> URL {
        guard isComponent(name) else { throw Refused(why: "isn't a folder name") }
        let url = folder.appendingPathComponent(name, isDirectory: true)
        switch kind(url) {
        case .directory: return url
        case .missing:
            guard mkdir(url.path, 0o755) == 0 || kind(url) == .directory else { throw Refused(why: "couldn't make \(name)/") }
            guard kind(url) == .directory else { throw Refused(why: "\(name)/ isn't a plain folder") }
            return url
        default: throw Refused(why: "\(name)/ is a symlink or not a folder")
        }
    }

    /// Writes `data` as `name` in `directory` without following a symlink: a new temporary file
    /// (`O_CREAT | O_EXCL | O_NOFOLLOW`), then renamed over the name.
    @discardableResult
    static func write(_ data: Data, as name: String, in directory: URL) throws -> URL {
        guard isComponent(name), kind(directory) == .directory else { throw Refused(why: "can't write \(name) there") }
        let target = directory.appendingPathComponent(name)
        guard kind(target) != .directory else { throw Refused(why: "\(name) is a folder") }
        let temporary = directory.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Refused(why: "couldn't write \(name): \(String(cString: strerror(errno)))") }
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        close(fd)
        guard written, rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            throw Refused(why: "couldn't write \(name)")
        }
        return target
    }
}

/// The captures folder: reading and writing a capture's manifest, and listing captures.
enum CaptureStore {
    static let manifestFile = "capture.json"
    static let summaryFile = "summary.md"

    static func write(_ manifest: CaptureManifest, to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try CapturePaths.write(encoder.encode(manifest), as: manifestFile, in: folder)
    }

    /// The manifest of a checked folder (`CapturePaths.folder`); refused when it is a symlink.
    static func read(_ folder: URL) throws -> CaptureManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CaptureManifest.self, from: Data(contentsOf: CapturePaths.file(manifestFile, in: folder)))
    }

    /// The capture folders directly in `root`, newest first, as canonical paths. A symlink, or
    /// anything outside `root` once resolved, is never listed. `finished`: only those with a
    /// `capture.json` (a capture still recording, or one a crash left, has none).
    static func folders(in root: URL, finished: Bool) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return entries.compactMap { entry -> (URL, Date)? in
            guard let folder = try? CapturePaths.folder(entry, root: root, finished: finished) else { return nil }
            return (folder, (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }
}
