import CryptoKit
import Foundation
import ShepherdCore

/// An additive, owner-managed checkout. Only the plan is committed on admission. Preparing and
/// inspecting Git runs off both serial queues; the worker never receives the Git admin grants.
struct OrchestratorIsolation: Codable, Sendable {
    let source: String
    private let sourceKeys: [String]
    var worktree: OrchestratorAssignment.Worktree
    private(set) var keys: [String]?
    /// Capped, team-local comparison of reports. No filenames go into the owner store or lead prompt.
    private var reportedPaths: Set<Data>?

    struct Review: Sendable {
        let summary: String
        var paths: Set<Data>?
    }

    init(source: String, assignment: AssignmentID, directory: URL) throws {
        self.source = source
        sourceKeys = OrchestratorOwner.writerKeys(source)
        let repo = PiHome.canonical(source)
        let root = PiHome.canonical(directory.path)
        guard source.hasPrefix("/"), !source.utf8.contains(0), sourceKeys.count == 2,
              !PiHome.isInside(root, repo), !PiHome.isInside(repo, root), GitWorktree.isRepo(repo) else {
            throw OrchestrationError("Isolation requires a Git checkout at the Space root outside private team storage.")
        }
        let branch = "orchestrator-" + assignment.rawValue
        let path = GitWorktree.destination(repo: repo, branch: branch, under: URL(fileURLWithPath: root))
        worktree = .init(path: path, branch: branch)
    }

    /// Why an automatic writer can't have a managed worktree now. Each reason is something the person can act on.
    enum Unavailable: Error, Equatable, Sendable {
        /// Not a Git checkout's own root folder, or inside (or around) team storage.
        case notACheckoutRoot
        /// HEAD names a branch with no commit yet.
        case noCommit
        /// The worktree's folder, branch, registration or reflog is already there.
        case occupied
        /// Packed refs larger than the owner reads on its queue.
        case tooLarge
        /// A link, special file or layout that can't be checked without running Git.
        case unusual(String)
        /// Packed refs changed while being read; the next check reads them again.
        case changing

        var reason: String {
            let after = " It runs in this Space when the writer ahead of it finishes."
            switch self {
            case .notACheckoutRoot: return OrchestratorOwner.unsupportedIsolation
            case .noCommit: return "automatic isolation starts from a committed HEAD, and this Space's HEAD names no commit yet." + after
            case .occupied:
                return "this assignment's worktree folder, branch or Git registration already exists, and is never adopted." + after
                    + " Inspect and remove the leftover to let it isolate."
            case .tooLarge:
                return "this repository's packed refs are larger than the \(packedRefsLimit >> 20) MiB the scheduler checks without running Git, so it can't confirm the worktree's branch is free." + after
                    + " Assign with isolated: true to have Git check instead."
            case .changing:
                return "this repository's packed refs changed while they were being checked; the next check reads them again." + after
            case .unusual(let what):
                return "this repository's \(what) can't be checked safely without running Git." + after
                    + " Assign with isolated: true to have Git check instead."
            }
        }
    }

    /// A writer assigned without an explicit checkout choice, when its shared checkout is taken: the managed worktree it
    /// would get, or why it can't have one. Never broadens a Space: its folder must be the checkout's own root (a `.git`
    /// there), outside team storage, with a branch or detached HEAD that names a commit, and nothing may already be at the
    /// worktree's folder, branch (loose or packed), registration or reflog. Runs on the owner's queue, so it reads only
    /// small regular files and at most `packedRefsLimit` bytes of packed refs, matched as bytes; it never follows a final
    /// symlink, never waits on a FIFO or device and runs no Git. `prepare()` still verifies everything with Git.
    static func placement(source: String, assignment: AssignmentID, directory: URL) -> Result<Self, Unavailable> {
        guard let plan = try? Self(source: source, assignment: assignment, directory: directory) else { return .failure(.notACheckoutRoot) }
        var info = stat()
        guard lstat(plan.worktree.path, &info) != 0, errno == ENOENT else { return .failure(.occupied) }
        return metadata(source, branch: plan.worktree.branch).map { _ in plan }
    }

    static func automatic(source: String, assignment: AssignmentID, directory: URL) -> Self? {
        try? placement(source: source, assignment: assignment, directory: directory).get()
    }

    static func committedHead(_ repo: String) -> Bool { (try? metadata(repo, branch: nil).get()) != nil }

    static let packedRefsLimit = 32 << 20

    /// The repository's common Git directory when `source` is a checkout's root whose HEAD names a commit and, given a
    /// `branch`, nothing named `refs/heads/<branch>` (or below it) exists yet. A loose ref is read only inside the common
    /// directory, and a HEAD ref name that could leave `refs/heads` is refused.
    static func metadata(_ source: String, branch: String?) -> Result<String, Unavailable> {
        let repo = PiHome.canonical(source)
        func text(_ path: String, limit: Int = 4096) -> String? {
            smallFile(path, limit: limit).flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func resolve(_ path: String, from base: String) -> String {
            PiHome.canonical(path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path))
        }
        func directory(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }
        func absent(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT
        }
        func commit(_ value: Substring) -> Bool { [40, 64].contains(value.count) && value.allSatisfy(\.isHexDigit) }
        let dot = (repo as NSString).appendingPathComponent(".git")
        var info = stat()
        guard lstat(dot, &info) == 0 else { return .failure(.notACheckoutRoot) }
        let admin: String
        switch info.st_mode & S_IFMT {
        case S_IFDIR: admin = dot
        case S_IFREG:
            guard let line = text(dot), line.hasPrefix("gitdir: "), !line.contains("\n") else { return .failure(.unusual(".git file")) }
            admin = resolve(String(line.dropFirst(8)), from: repo)
        default: return .failure(.unusual(".git link or special file"))
        }
        let common = text(admin + "/commondir").map { resolve($0, from: admin) } ?? admin
        // `prepare()` requires an ordinary repository's own .git as the common directory (not a submodule's).
        guard directory(admin), directory(common), common.hasSuffix("/.git") else { return .failure(.unusual("Git directory layout")) }
        guard let head = text(admin + "/HEAD") else { return .failure(.unusual("HEAD file")) }
        var ref: String?
        if !commit(Substring(head)) {
            guard head.hasPrefix("ref: refs/heads/"), !head.contains("\n") else { return .failure(.unusual("HEAD")) }
            let name = String(head.dropFirst(5))
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard name.utf8.count <= 1024, parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }),
                  !name.contains(where: { $0.isWhitespace || "~^:?*[\\".contains($0) || $0.asciiValue.map { $0 < 0x20 || $0 == 0x7f } == true })
            else { return .failure(.unusual("HEAD")) }
            ref = name
        }
        if directory(common + "/reftable") { return .failure(.unusual("reftable ref storage")) }
        if let branch {
            for leftover in ["/worktrees/", "/refs/heads/", "/logs/refs/heads/"] where !absent(common + leftover + branch) {
                return .failure(.occupied)
            }
        }
        if let name = ref {
            let loose = common + "/" + name
            if PiHome.isInside(PiHome.canonical(loose), common), let value = text(loose, limit: 256) {
                guard commit(Substring(value)) else { return .failure(.unusual("HEAD branch file")) }
                ref = nil   // resolved
            }
        }
        guard ref != nil || branch != nil else { return .success(common) }
        let packed = ownedFile(common + "/packed-refs", limit: packedRefsLimit) { bytes in
            let found = packedRefs(bytes, head: ref, branch: branch)
            return (head: ref == nil || found.head, taken: found.taken)
        }
        switch packed {
        case .missing: return ref == nil ? .success(common) : .failure(.noCommit)
        case .tooLarge: return .failure(.tooLarge)
        case .unusable: return .failure(.unusual("packed-refs file"))
        case .changed: return .failure(.changing)
        case .read(let found):
            if found.taken { return .failure(.occupied) }
            return found.head ? .success(common) : .failure(.noCommit)
        }
    }

    /// One pass over packed refs (`<hash> <ref>` lines; `^<hash>` peel and `#` comment lines never match): whether
    /// `head` is there exactly, and whether `refs/heads/<branch>` or any ref below it (which would block creating it)
    /// is. Lines are found with `memchr` and names compared with `memcmp`, so 200,000 refs cost about a millisecond and
    /// no strings. A name that merely starts with another ("refs/heads/a" and "refs/heads/ab") doesn't match.
    static func packedRefs(_ bytes: UnsafeRawBufferPointer, head: String?, branch: String?) -> (head: Bool, taken: Bool) {
        guard let start = bytes.baseAddress, !bytes.isEmpty else { return (false, false) }
        let end = start + bytes.count
        let headName = Array((head ?? "").utf8), branchName = Array(("refs/heads/" + (branch ?? "")).utf8)
        func hex(_ line: UnsafeRawPointer, _ count: Int) -> Bool {
            (0..<count).allSatisfy { i in
                let byte = line.load(fromByteOffset: i, as: UInt8.self)
                return (48...57).contains(byte) || (97...102).contains(byte) || (65...70).contains(byte)
            }
        }
        return headName.withUnsafeBytes { headBytes in
            branchName.withUnsafeBytes { branchBytes in
                var found = (head: false, taken: false)
                var line = start
                while line < end {
                    let newline = memchr(line, 0x0A, line.distance(to: end)).map { UnsafeRawPointer($0) } ?? end
                    var length = line.distance(to: newline)
                    if length > 0 && line.load(fromByteOffset: length - 1, as: UInt8.self) == 0x0D { length -= 1 }
                    let hash = length > 40 && line.load(fromByteOffset: 40, as: UInt8.self) == 0x20 ? 40
                        : length > 64 && line.load(fromByteOffset: 64, as: UInt8.self) == 0x20 ? 64 : 0
                    if hash > 0 {
                        let ref = line + hash + 1, count = length - hash - 1
                        if head != nil, count == headBytes.count, memcmp(ref, headBytes.baseAddress!, count) == 0, hex(line, hash) {
                            found.head = true
                        }
                        if branch != nil, count >= branchBytes.count, memcmp(ref, branchBytes.baseAddress!, branchBytes.count) == 0,
                           count == branchBytes.count || ref.load(fromByteOffset: branchBytes.count, as: UInt8.self) == 0x2F, hex(line, hash) {
                            found.taken = true
                            break
                        }
                        if found.head && branch == nil { break }
                    }
                    line = newline + 1
                }
                return found
            }
        }
    }

    enum Owned<T> {
        case missing, tooLarge, unusable
        /// The file was shorter or longer than it was when opened, or changed while read: nothing was concluded.
        case changed
        case read(T)
    }

    /// `body` over a private copy of a regular file of at most `limit` bytes: no final symlink, FIFO or device, opening
    /// never waits for a writer, and nothing is mapped, so a file truncated meanwhile can't fault the host. The copy must
    /// be exactly the size the file had when opened and the file unchanged after reading, or the result is `.changed`.
    static func ownedFile<T>(_ path: String, limit: Int, _ body: (UnsafeRawBufferPointer) -> T) -> Owned<T> {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .unusable }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { return .unusable }
        guard before.st_size <= limit else { return .tooLarge }
        let size = Int(before.st_size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size + 1, alignment: 16)
        defer { buffer.deallocate() }
        switch readExactly(size, into: buffer, { pointer, count, offset in pread(fd, pointer, count, off_t(offset)) }) {
        case .unusable: return .unusable
        case .changed, .missing, .tooLarge: return .changed
        case .read: break
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == before.st_size, after.st_ino == before.st_ino, after.st_dev == before.st_dev,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        else { return .changed }
        return .read(body(UnsafeRawBufferPointer(rebasing: buffer[0..<size])))
    }

    /// Exactly `size` bytes into `buffer` (which holds `size + 1`) through `read(pointer, count, offset)`, a `pread`:
    /// EINTR is retried; any other error, or a count it can't have read, is `.unusable`; ending early, or finding a byte
    /// past `size` (the file grew), is `.changed`. Never more than `size + 1` bytes are requested in all.
    static func readExactly(_ size: Int, into buffer: UnsafeMutableRawBufferPointer,
                            _ read: (UnsafeMutableRawPointer, Int, Int) -> Int) -> Owned<Void> {
        guard size >= 0, buffer.count == size + 1, let base = buffer.baseAddress else { return .unusable }
        var total = 0
        while total <= size {
            errno = 0
            let count = read(base + total, size + 1 - total, total)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= size + 1 - total else { return .unusable }
            if count == 0 { break }
            total += count
        }
        return total == size ? .read(()) : .changed
    }

    /// The contents of a regular file of at most `limit` bytes. A final symlink, a FIFO, a device or a larger file is nil,
    /// and opening never waits for a writer.
    static func smallFile(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
        var data = Data(count: limit + 1)
        var total = 0
        while total <= limit {
            let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, limit + 1 - total) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            total += count
        }
        guard total <= limit else { return nil }
        return data.prefix(total)
    }

    private static let changed = OrchestrationError("Isolated checkout, branch or original Space changed. Inspect the retained worktree; no edits were integrated or discarded.")

    /// Never adopt an existing directory on first use, or recreate a missing checkout on retry.
    func prepare() throws -> Self {
        var result = self
        let repo = PiHome.canonical(source)
        let path = worktree.path
        guard OrchestratorOwner.sameFolder(sourceKeys, OrchestratorOwner.writerKeys(source)), PiHome.canonical(path) == path,
              try git(repo, ["rev-parse", "--show-toplevel"]) == repo + "\n" else { throw Self.changed }
        let common = try git(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).dropLast()
        let admin = String(common)
        guard admin.hasSuffix("/.git"), PiHome.canonical(admin) == admin else { throw Self.changed }
        let listing = ["worktree", "list", "--porcelain", "-z"]
        guard try git(repo, listing).components(separatedBy: "\0").contains("worktree " + repo) else { throw Self.changed }
        if let keys {
            // Keys an older host stored may spell the same folder differently; store today's spelling.
            let current = OrchestratorOwner.writerKeys(path)
            guard OrchestratorOwner.sameFolder(keys, current) else { throw Self.changed }
            result.keys = current
        } else {
            let base = String(try git(repo, ["rev-parse", "--verify", "HEAD^{commit}"]).dropLast())
            guard [40, 64].contains(base.count), base.allSatisfy(\.isHexDigit) else { throw Self.changed }
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let arguments = try GitWorktree.addArguments(destination: path, branch: worktree.branch, from: base, checkout: true)
            guard PiHome.canonical(path) == path, OrchestratorOwner.sameFolder(sourceKeys, OrchestratorOwner.writerKeys(source)) else { throw Self.changed }
            _ = try git(repo, arguments, createIn: admin)
            result.worktree.base = base
            result.keys = OrchestratorOwner.writerKeys(path)
        }
        guard PiHome.canonical(path) == path, result.keys?.count == 2,
              try git(repo, listing).components(separatedBy: "\0").contains("worktree " + path),
              try git(path, ["rev-parse", "--show-toplevel"]) == path + "\n",
              try git(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) == admin + "\n",
              try git(path, ["symbolic-ref", "HEAD"]) == "refs/heads/" + worktree.branch + "\n",
              let base = result.worktree.base,
              try git(path, ["rev-parse", "HEAD"]) == base + "\n" else { throw Self.changed }
        result.worktree.review = nil
        result.reportedPaths = nil
        return result
    }

    /// A point-in-time warning, not a mergeability verdict. Include new files and changes to the
    /// original's HEAD, index and working tree; never refresh either index or run repository code.
    func review() -> Review {
        let unknown = Review(summary: "Could not check conflicts. Inspect both checkouts manually.")
        guard let base = worktree.base, OrchestratorOwner.sameFolder(keys, OrchestratorOwner.writerKeys(worktree.path)),
              OrchestratorOwner.sameFolder(sourceKeys, OrchestratorOwner.writerKeys(source)) else { return unknown }
        func files(_ path: String) throws -> Set<String> {
            let diff = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "-z"]
            let tracked = try git(path, diff + [base, "--"])
            // A dirty file can match base again while the index still contains an unrelated edit.
            let staged = try git(path, diff + ["--cached", base, "--"])
            let new = try git(path, ["ls-files", "--others", "--exclude-standard", "-z"])
            return Set((tracked + staged + new).split(separator: "\0").map { $0.lowercased() })
        }
        do {
            let edited = try files(worktree.path)
            let overlap = try edited.intersection(files(source))
            let conflicts = overlap.isEmpty ? "No overlapping Space paths observed. Recheck before integrating."
                : "Possible conflicts with the Space on \(overlap.count) path(s); reconcile manually."
            var review = Review(summary: "\(edited.count) changed path(s). " + conflicts)
            if edited.count <= 256 {
                review.paths = Set(edited.map { Data(SHA256.hash(data: Data($0.utf8)).prefix(16)) })
            }
            return review
        } catch { return unknown }
    }

    mutating func record(_ review: Review?, alongside others: some Sequence<OrchestratorIsolation>) {
        reportedPaths = review?.paths
        var summary = review?.summary ?? "Check conflicts manually; the outcome was not confirmed."
        var unchecked = false
        var conflicts = 0
        for other in others where other.sourceKeys == sourceKeys && other.worktree.path != worktree.path {
            guard let reportedPaths, let prior = other.reportedPaths else { unchecked = true; continue }
            if !reportedPaths.isDisjoint(with: prior) { conflicts += 1 }
        }
        if conflicts > 0 { summary += " Possible conflicts with \(conflicts) other isolated report(s) in this team." }
        if unchecked { summary += " Some isolated work is still running or could not be compared." }
        worktree.review = summary
    }

    var guidance: String {
        let location = "Branch \(worktree.branch), worktree \(worktree.path)."
        guard let base = worktree.base else { return location + " Preparation not confirmed. Check the retained location before retrying." }
        return "\(location) Base \(base). \(worktree.review ?? "") Nothing was integrated. In that worktree review git status --short (including new files) and git diff \(base) --. Compare against the current Space and other worktrees. Only with authorization, commit selected files there and cherry-pick into a clean target, resolving conflicts manually. Keep it until integration is confirmed; then use git worktree remove without force."
    }

    /// Only Apple's Git, offline, with hooks, shell filters and index refresh disabled. Worktree
    /// creation may write only its new tree, registration, branch and reflog, not the source index.
    private func git(_ cwd: String, _ arguments: [String], createIn admin: String? = nil) throws -> String {
        var command = ["/usr/bin/sandbox-exec"]
        var profile = PeerCheckouts.profile
        if let admin {
            let name = worktree.branch
            let registration = admin + "/worktrees/" + name
            let ref = admin + "/refs/heads/" + name
            let log = admin + "/logs/refs/heads/" + name
            var info = stat()
            for file in [worktree.path, registration, ref, ref + ".lock", log] {
                guard PiHome.canonical(file) == file, lstat(file, &info) != 0, errno == ENOENT else { throw Self.changed }
            }
            command += ["-D", "TREE=" + worktree.path, "-D", "REG=" + registration, "-D", "PARENT=" + admin + "/worktrees",
                        "-D", "REF=" + ref, "-D", "LOCK=" + ref + ".lock", "-D", "LOG=" + log]
            profile += """

                (allow file-write* (subpath (param "TREE")) (subpath (param "REG"))
                    (literal (param "REF")) (literal (param "LOCK")) (literal (param "LOG")))
                (allow file-write-create (literal (param "PARENT")))
                """
        }
        command += ["-p", profile, "/usr/bin/git", "--no-optional-locks", "-C", cwd, "-c", "core.hooksPath=/dev/null",
                    "-c", "core.fsmonitor=false", "-c", "submodule.recurse=false", "-c", "core.splitIndex=false"] + arguments
        let result = try BoundedCommand.run(command, environment: PeerCheckouts.environment,
                                            timeout: admin == nil ? 5 : 120, outputLimit: 4 << 20)
        guard result.status == 0, let output = String(data: result.output, encoding: .utf8) else {
            throw OrchestrationError("Git could not verify or prepare this isolated worktree. Use a local Git Space with a committed HEAD. No shared checkout fallback.")
        }
        return output
    }
}
