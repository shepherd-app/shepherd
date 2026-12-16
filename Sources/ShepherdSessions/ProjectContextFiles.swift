import CryptoKit
import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Project coordinator's read-only file view (project_list_files, project_read_file).
///
/// A Space is read from git's object store at its base ref, never from its working tree: only committed, tracked content exists
/// there, so uncommitted, untracked and .gitignored files are never visible and no path is opened through the filesystem. Every
/// lookup is made against the Space's own tree object with `cat-file --follow-symlinks`, so git resolves a symlink inside that
/// tree and reports one that leaves it (`..` past the Space root, an absolute target) instead of following it; those are refused.
/// Text is redacted exactly as Project results are (`NativeRedaction.projectData`) before it is measured, hashed and paged, and
/// pages end on a character boundary. Artifacts are read through the owner's descriptor-pinned Files directory.
enum ProjectContextFiles {
    static let pageBytes = 16 * 1024
    static let listPage = 200
    static let maximumFileBytes = 2 * 1024 * 1024
    static let maximumEntries = 50_000

    static func failure(_ code: String, _ message: String) -> LogicalProjectsError { .init(code, message) }

    /// A Space's tree at one commit of its base ref.
    struct Tree: Sendable {
        /// Where git runs: the Space's directory.
        let directory: String
        let ref: String
        let commit: String
        /// The Space root's tree object at `commit`; every lookup is relative to it.
        let root: String
    }

    /// `path` as components under the Space root: relative, no `.`/`..`/empty components or control characters.
    static func components(_ path: String?) throws -> [String] {
        guard var path, !path.isEmpty, path != "/" else { return [] }
        if path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.utf8.count <= 1024, !path.hasPrefix("/"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }) else {
            throw failure("path_escape", "Use a relative path inside the Space, without '.' or '..' components.")
        }
        return parts
    }

    /// Key and credential files are refused by name, as publication refuses them; their content would be redacted anyway.
    static func credentialFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == ".env" || lower.hasPrefix(".env.")
            || ["id_rsa", "id_ed25519", "credentials", "keychain", "secrets"].contains((lower as NSString).deletingPathExtension)
            || ["pem", "key", "p12", "pfx", "mobileprovision"].contains((lower as NSString).pathExtension)
    }

    // MARK: git

    enum Lookup: Equatable {
        case object(id: String, type: String, size: Int64)
        /// A symlink on the way points outside the tree the lookup started from.
        case escapes
        case missing
    }

    static func git(_ arguments: [String], in directory: String, input: Data? = nil) throws -> ChangesGit.Result {
        let result = try ChangesGit.run(arguments, in: directory, input: input, timeout: 15)
        guard result.status == 0 else { throw failure("git_failed", "git \(arguments.first ?? "") failed: \(GitOutputText.failure(result.stderr, byteLimit: 200))") }
        return result
    }

    static func lookup(_ object: String, in directory: String, followSymlinks: Bool) throws -> Lookup {
        let result = try git(["cat-file", "--batch-check"] + (followSymlinks ? ["--follow-symlinks"] : []), in: directory, input: Data((object + "\n").utf8))
        let first = result.text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if first.hasPrefix("symlink ") { return .escapes }
        let fields = first.split(separator: " ").map(String.init)
        guard fields.count == 3, ["blob", "tree", "commit"].contains(fields[1]), let size = Int64(fields[2]),
              fields[0].allSatisfy(\.isHexDigit) else { return .missing }
        return .object(id: fields[0], type: fields[1], size: size)
    }

    /// The Space at `directory` as committed at `ref` (a base the caller resolved, or HEAD).
    static func tree(directory: String, ref: String) throws -> Tree {
        guard !ref.hasPrefix("-"), !ref.contains(":"), !ref.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }) else {
            throw failure("invalid_ref", "Unusable base ref.")
        }
        let prefix: String
        do { prefix = try git(["rev-parse", "--show-prefix"], in: directory).trimmed }
        catch { throw failure("not_a_repository", "This Space is not a git checkout; its files are read from git at its base ref.") }
        guard case .object(let commit, "commit", _) = try lookup("\(ref)^{commit}", in: directory, followSymlinks: false) else {
            throw failure("no_base_ref", "The Space's base ref \(ref) names no commit here.")
        }
        let rootName = prefix.isEmpty ? "\(commit)^{tree}" : "\(commit):\(prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix)"
        guard case .object(let root, "tree", _) = try lookup(rootName, in: directory, followSymlinks: false) else {
            throw failure("not_found", "The Space's directory is not in \(ref).")
        }
        return Tree(directory: directory, ref: ref, commit: commit, root: root)
    }

    /// Resolves `parts` inside the Space root, symlinks included, refusing anything that leaves it.
    static func resolve(_ parts: [String], in tree: Tree) throws -> (id: String, type: String, size: Int64) {
        if parts.isEmpty { return (tree.root, "tree", 0) }
        switch try lookup("\(tree.root):\(parts.joined(separator: "/"))", in: tree.directory, followSymlinks: true) {
        case .object(let id, let type, let size): return (id, type, size)
        case .escapes: throw failure("path_escape", "That path leads outside the Space through a symlink; it is not readable.")
        case .missing: throw failure("not_found", "No such tracked path in the Space at \(tree.ref).")
        }
    }

    // MARK: Listing

    static func list(_ tree: Tree, spaceID: SpaceID, path: String?, recursive: Bool, offset: Int, sha256: String?) throws -> ProjectContextListing {
        let parts = try components(path)
        let directory = try resolve(parts, in: tree)
        guard directory.type == "tree" else { throw failure("not_a_directory", "That path is a file; read it with project_read_file.") }
        // --full-tree: run from a Space below the repository root, ls-tree would otherwise keep only entries under that prefix.
        let output = try git(["ls-tree", "--full-tree", "-z", "-l"] + (recursive ? ["-r"] : []) + [directory.id], in: tree.directory).stdout
        let base = parts.joined(separator: "/")
        var entries: [ProjectContextListing.Entry] = []
        for record in output.split(separator: 0) {
            // "<mode> <type> <object> <size>\t<path>", the size right-aligned with spaces.
            guard let tab = record.firstIndex(of: UInt8(ascii: "\t")) else { continue }
            let fields = String(decoding: record[..<tab], as: UTF8.self).split(separator: " ")
            let name = String(decoding: record[record.index(after: tab)...], as: UTF8.self)
            guard fields.count == 4 else { continue }
            let kind: ProjectContextListing.Entry.Kind = switch (fields[0], fields[1]) {
            case ("120000", _): .symlink
            case (_, "tree"): .directory
            case (_, "commit"): .submodule
            default: .file
            }
            let full = base.isEmpty ? name : base + "/" + name
            if kind == .file, credentialFile((name as NSString).lastPathComponent) { continue }
            entries.append(.init(path: full, kind: kind, size: kind == .file ? Int64(fields[3]) : nil))
            guard entries.count <= maximumEntries else { throw failure("listing_too_large", "Over \(maximumEntries) entries; list a subdirectory.") }
        }
        let digest = hash(Data(entries.map { "\($0.kind.rawValue)\t\($0.size.map(String.init) ?? "-")\t\($0.path)\n" }.joined().utf8))
        let page = try entryPage(entries, offset: offset, sha256: sha256, digest: digest)
        return .init(spaceID: spaceID, path: base, ref: tree.ref, commit: tree.commit, entries: page.entries, total: entries.count,
                     offset: offset, nextOffset: page.next, sha256: digest)
    }

    static func listArtifacts(_ artifacts: [ProjectArtifactReceipt], offset: Int, sha256: String?) throws -> ProjectContextListing {
        let entries = artifacts.filter { $0.state == .ready }
            .map { ProjectContextListing.Entry(path: $0.artifactName, kind: .file, size: $0.size, artifactID: $0.id, taskID: $0.taskID) }
        let digest = hash(Data(entries.map { "\($0.artifactID?.uuidString ?? "")\t\($0.size ?? 0)\t\($0.path)\n" }.joined().utf8))
        let page = try entryPage(entries, offset: offset, sha256: sha256, digest: digest)
        return .init(spaceID: nil, path: "", entries: page.entries, total: entries.count, offset: offset, nextOffset: page.next, sha256: digest)
    }

    static func entryPage(_ entries: [ProjectContextListing.Entry], offset: Int, sha256: String?,
                          digest: String) throws -> (entries: [ProjectContextListing.Entry], next: Int?) {
        try continuation(offset: Int64(offset), total: Int64(entries.count), sha256: sha256, digest: digest)
        let end = min(offset + listPage, entries.count)
        return (Array(entries[offset..<end]), end < entries.count ? end : nil)
    }

    // MARK: Reading

    static func read(_ tree: Tree, spaceID: SpaceID, path: String?, offset: Int64, sha256: String?) throws -> ProjectContextFile {
        let parts = try components(path)
        guard let name = parts.last else { throw failure("not_a_file", "Name a file inside the Space.") }
        guard !credentialFile(name) else { throw failure("secret_path", "Key and credential files are not readable.") }
        let object = try resolve(parts, in: tree)
        guard object.type == "blob" else {
            throw failure(object.type == "tree" ? "not_a_file" : "unsupported", object.type == "tree" ? "That path is a directory; list it with project_list_files." : "Submodules are not readable.")
        }
        guard object.size <= maximumFileBytes else { throw failure("file_too_large", "Files over \(maximumFileBytes / 1024 / 1024) MiB are not readable.") }
        let bytes = try git(["cat-file", "blob", object.id], in: tree.directory).stdout
        guard bytes.count == object.size else { throw failure("git_failed", "git returned a different size than it listed.") }
        let page = try page(bytes, offset: offset, sha256: sha256)
        return .init(spaceID: spaceID, path: parts.joined(separator: "/"), ref: tree.ref, commit: tree.commit, totalBytes: page.total,
                     sha256: page.digest, offset: offset, text: page.text, nextOffset: page.next, redacted: page.redacted)
    }

    static func readArtifact(_ artifact: ProjectArtifactReceipt, projectID: ProjectID, stateURL: URL, offset: Int64, sha256: String?) throws -> ProjectContextFile {
        guard artifact.state == .ready else { throw failure("not_found", "That artifact is not published.") }
        guard artifact.size <= maximumFileBytes else { throw failure("file_too_large", "Artifacts over \(maximumFileBytes / 1024 / 1024) MiB are not readable here.") }
        let bytes = try LogicalProjectDirectory.withArtifact(id: projectID, path: artifact.relativePath, beside: stateURL, folder: false) { fd, info in
            guard info.st_size == artifact.size else { throw failure("artifact_changed", "The artifact's size no longer matches its receipt.") }
            return try ProjectPublicationFiles.readBounded(fd, limit: maximumFileBytes)
        }
        guard hash(bytes) == artifact.sha256 else { throw failure("artifact_changed", "The artifact no longer matches its published digest.") }
        let page = try page(bytes, offset: offset, sha256: sha256)
        return .init(artifactID: artifact.id, path: artifact.artifactName, totalBytes: page.total, sha256: page.digest, offset: offset,
                     text: page.text, nextOffset: page.next, redacted: page.redacted)
    }

    /// One page of `raw` once redacted: never splits a character, and a continuation must quote the first page's digest.
    static func page(_ raw: Data, offset: Int64, sha256: String?) throws -> (text: String, total: Int64, digest: String, next: Int64?, redacted: Bool) {
        guard !raw.contains(0), let original = String(data: raw, encoding: .utf8) else {
            throw failure("binary_file", "Only UTF-8 text is readable.")
        }
        let text = NativeRedaction.projectData(original)
        let bytes = Array(text.utf8), total = Int64(bytes.count), digest = hash(Data(bytes))
        try continuation(offset: offset, total: total, sha256: sha256, digest: digest)
        let start = Int(offset)
        guard start == bytes.count || bytes[start] & 0xC0 != 0x80 else { throw failure("invalid_offset", "Continue only at a nextOffset this tool returned.") }
        var end = min(start + pageBytes, bytes.count)
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 { end -= 1 }
        return (String(decoding: bytes[start..<end], as: UTF8.self), total, digest, end < bytes.count ? Int64(end) : nil, text != original)
    }

    static func continuation(offset: Int64, total: Int64, sha256: String?, digest: String) throws {
        guard offset >= 0, offset <= total, offset == 0 || sha256 != nil else {
            throw failure("invalid_page", "Start at offset 0; continue only with nextOffset and the first page's sha256.")
        }
        guard sha256 == nil || sha256?.lowercased() == digest else {
            throw failure("content_changed", "The content changed since that page; start again at offset 0 without sha256.")
        }
    }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
