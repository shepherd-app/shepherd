import Foundation
import Darwin
import CryptoKit
import ShepherdProtocol

/// New thread's "worktree" option and the space context menu's
/// "New Worktree…": create a git worktree beside the checkout and start an
/// agent there. This is the one deliberate exception to "Shepherd does not
/// mutate repository state" — explicit, user-initiated, and additive (a new
/// branch + directory). The single subtractive counterpart is `remove`,
/// reachable only through the confirmed Delete Worktree Agent dialog. AutomaticClose
/// has separate checks and never uses the confirmed removal path.
public enum GitWorktree {
    public struct Failure: LocalizedError {
        public let message: String
        /// Ownership was proven but the checkout's contents block disposal (unrecognized ignored outputs, uncommitted
        /// work, commits kept only here, unverifiable index entries): a settled thread may retire while its checkout
        /// and branch stay untouched. False keeps the thread too: ownership itself is unproven, or the checkout
        /// changed under the check.
        public let contentBlocked: Bool
        public var errorDescription: String? { message }
        public init(message: String, contentBlocked: Bool = false) {
            self.message = message
            self.contentBlocked = contentBlocked
        }
    }

    /// Cheap probe for showing the sheet row. `.git` may be a directory (a
    /// primary checkout) or a file (an existing worktree).
    public static func isRepo(_ path: String) -> Bool {
        FileManager.default.fileExists(
            atPath: ((path as NSString).expandingTildeInPath as NSString)
                .appendingPathComponent(".git")
        )
    }

    /// Where `add` will put the worktree: Shepherd's own
    /// `<support>/worktrees/<repo>-<hash>/<branch>`, so projects' parent folders
    /// stay clean. The hash of the repo path keeps same-named repos apart.
    public static func destination(repo: String, branch: String) -> String {
        destination(repo: repo, branch: branch, under: ShepherdPaths.supportDirectory())
    }

    static func destination(repo: String, branch: String, under directory: URL) -> String {
        let repoPath = (repo as NSString).expandingTildeInPath
        let hash = SHA256.hash(data: Data(repoPath.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return directory
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent("\((repoPath as NSString).lastPathComponent)-\(hash)", isDirectory: true)
            // Branch names may contain '/'; the directory name must not.
            .appendingPathComponent(branch.replacingOccurrences(of: "/", with: "-")).path
    }

    /// The pre-support-folder sibling `<repo>-<branch>`, for agents created before
    /// worktrees moved that never recorded `worktreePath`.
    public static func existingDestination(repo: String, branch: String) -> String {
        let repoPath = (repo as NSString).expandingTildeInPath
        let legacy = ((repoPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent((repoPath as NSString).lastPathComponent + "-" + branch.replacingOccurrences(of: "/", with: "-"))
        let current = destination(repo: repo, branch: branch)
        return !FileManager.default.fileExists(atPath: current) && FileManager.default.fileExists(atPath: legacy) ? legacy : current
    }

    /// A disposable, readable branch for the New Worktree sheet:
    /// `agent/<adjective>-<noun>-<4 digits>`. The suffix keeps repeat
    /// creations from colliding; the user can always type their own.
    public static func generatedBranch() -> String {
        let adjectives = [
            "calm", "brave", "quiet", "amber", "bright", "clever", "eager", "gentle",
            "lucid", "mellow", "noble", "rapid", "solid", "swift", "vivid", "warm",
        ]
        let nouns = [
            "stone", "river", "cedar", "comet", "ember", "falcon", "harbor", "lantern",
            "meadow", "otter", "pine", "quartz", "raven", "summit", "tide", "willow",
        ]
        let number = Int.random(in: 1000...9999)
        return "agent/\(adjectives.randomElement()!)-\(nouns.randomElement()!)-\(number)"
    }

    public struct Identity: Equatable {
        public var repo: String
        public var path: String
        public var branch: String
        public var base: String?
        public init(repo: String, path: String, branch: String, base: String?) {
            self.repo = repo
            self.path = path
            self.branch = branch
            self.base = base
        }
    }

    /// Folder containing this repository's registered linked worktrees. Git
    /// is authoritative because worktrees may live somewhere other than the
    /// primary checkout's parent. Falls back to that parent before the first
    /// linked worktree exists.
    public static func importDirectory(repo: String) -> String {
        let canonicalRepo = URL(fileURLWithPath: (repo as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardized.path
        if let output = try? run(["-C", canonicalRepo, "worktree", "list", "--porcelain", "-z"]),
           let linked = output.components(separatedBy: "\0")
            .compactMap({ field -> String? in
                guard field.hasPrefix("worktree ") else { return nil }
                return String(field.dropFirst("worktree ".count))
            })
            .map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardized.path })
            .first(where: { $0 != canonicalRepo }) {
            return URL(fileURLWithPath: linked).deletingLastPathComponent().path
        }
        return URL(fileURLWithPath: canonicalRepo).deletingLastPathComponent().path
    }

    /// Exact registered checkout membership, not a caller-controlled `.git` pointer or folder name.
    public static func containsCheckout(repo: String, checkout: String) throws -> Bool {
        let wanted = PiHome.canonical(checkout)
        let output = try run(["-C", PiHome.canonical(repo), "worktree", "list", "--porcelain", "-z"])
        return output.components(separatedBy: "\0").contains { field in
            field.hasPrefix("worktree ") && PiHome.canonical(String(field.dropFirst("worktree ".count))) == wanted
        }
    }

    /// Canonical primary checkout for any checkout in a repository. Git's
    /// common directory is more reliable than filesystem spelling alone on
    /// macOS runners where temporary paths may have aliases.
    public static func primaryCheckout(at path: String) throws -> String {
        let checkout = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardized.path
        let commonDir = try run([
            "-C", checkout, "rev-parse", "--path-format=absolute", "--git-common-dir",
        ]).trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: commonDir).deletingLastPathComponent()
            .resolvingSymlinksInPath().standardized.path
    }

    /// `path`'s folder in its checkout, from the top ("apps/web"): where a new worktree's thread starts when its Space is a
    /// folder of a larger repository. Nil at the top or outside git.
    public static func folderInCheckout(_ path: String) -> String? {
        guard let prefix = try? run(["-C", (path as NSString).expandingTildeInPath, "rev-parse", "--show-prefix"])
            .trimmingCharacters(in: .whitespacesAndNewlines), !prefix.isEmpty else { return nil }
        return prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
    }

    /// Read an existing linked worktree's primary checkout, branch, and best
    /// local base. A primary checkout is rejected because it belongs as a
    /// Space, not as a worktree Agent beneath itself. A detached HEAD (a stopped rebase, a checked-out
    /// commit) is refused unless `allowDetached`, which only Delete Worktree passes: `branch` is then "".
    public static func identity(at path: String, allowDetached: Bool = false) throws -> Identity {
        let checkout = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardized.path
        let commonDir = try run(["-C", checkout, "rev-parse", "--path-format=absolute", "--git-common-dir"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let gitDir = try run(["-C", checkout, "rev-parse", "--path-format=absolute", "--git-dir"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard commonDir != gitDir else {
            throw Failure(message: "Choose a linked git worktree, not the primary checkout")
        }
        let branch = try run(["-C", checkout, "branch", "--show-current"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowDetached || !branch.isEmpty else {
            throw Failure(message: "Detached worktrees cannot be imported")
        }
        let repo = try primaryCheckout(at: checkout)
        let base = (try? run([
            "-C", checkout, "symbolic-ref", "--short", "refs/remotes/origin/HEAD",
        ]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Identity(repo: repo, path: checkout, branch: branch, base: base?.isEmpty == false ? base : nil)
    }

    /// `git worktree add [--no-track] -b <branch> <repo>-<branch> [<start>]`
    /// — see `destination`. With no `from`, git branches from HEAD (the
    /// primary checkout's current commit); an explicit start point also gets
    /// `--no-track`, because branching from `origin/<default>` would
    /// otherwise set *that* as upstream and a bare `git push` inside the
    /// worktree would aim at the default branch. Returns the new worktree's
    /// absolute path.
    ///
    /// `checkout: false` (`--no-checkout`) makes the worktree and its branch and leaves the folder empty but for its
    /// `.git` file: a fleet dispatch fills it itself, from files it already holds.
    ///
    /// The base resolves to the immutable commit it names before anything is created, and `requiring` (an
    /// orchestrator parent's verified tip) is checked against that commit: a refusal leaves no branch, no folder,
    /// and no hook run behind, and nothing is ever forcibly cleaned. The checkout itself starts from the resolved
    /// commit, so the base cannot move under it; the base as named is still what gets recorded and shown.
    public static func add(repo: String, branch: String, from startPoint: String? = nil, checkout: Bool = true,
                           requiring: String? = nil) throws -> String {
        try create(repo: repo, branch: branch, from: startPoint, checkout: checkout, requiring: requiring, worker: false).path
    }

    static func addWorker(repo: String, branch: String, from startPoint: String?, requiring: String?) throws -> String? {
        try create(repo: repo, branch: branch, from: startPoint, checkout: true, requiring: requiring, worker: true).identity
    }

    private static func create(repo: String, branch: String, from startPoint: String?, checkout: Bool,
                               requiring: String?, worker: Bool) throws -> (path: String, identity: String?) {
        let repoPath = (repo as NSString).expandingTildeInPath
        guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.contains("\0"),
              (try? run(["-C", repoPath, "check-ref-format", "--branch", branch])) == branch + "\n" else {
            throw Failure(message: "“\(branch)” isn’t a valid branch name.")
        }
        if let requiring, !isCommitOID(requiring) {
            throw Failure(message: "The required base commit isn’t a commit id.")
        }
        let start = try resolveStartPoint(repo: repoPath, from: startPoint)
        if let requiring, (try? run(["-C", repoPath, "merge-base", "--is-ancestor", requiring, start])) == nil {
            throw Failure(message: "The base no longer has commit \(requiring.prefix(12)).")
        }
        let destination = destination(repo: repo, branch: branch)
        let arguments = try addArguments(destination: destination, branch: branch, from: start, checkout: checkout)
        // Retries stay for failures before anything was created. A branch left behind is never
        // deleted: no post-hoc evidence can prove it is ours — a hook can rename ours away and
        // replant the name at the same tip for another worktree — so the retry meets it and the
        // add refuses loudly instead.
        // Reserve an empty root exclusively before Git (and its hooks) can
        // populate it. A replacement during add cannot become our baseline.
        let reserved: AutomaticClose.FileIdentity?
        if worker {
            let parent = URL(fileURLWithPath: destination).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            guard mkdir(destination, 0o700) == 0 else { throw Failure(message: "Cannot reserve worker checkout.") }
            reserved = try AutomaticClose.FileIdentity(destination, type: .typeDirectory)
        } else { reserved = nil }
        try retryingUnreadableSibling {
            try run(["-C", repoPath] + parallelCheckout(repo: repoPath) + arguments)
        }
        guard let reserved else { return (destination, nil) }
        let identity = try AutomaticClose.creationIdentity(repo: repo, path: destination, branch: branch, reserved: reserved)
        return (destination, identity)
    }

    /// The commit `from` names now: a full id is used as-is, a local branch is pinned to `refs/heads/` so a tag
    /// with the same name can never shadow it, and anything else resolves as git reads it. Throws without
    /// creating anything when the base names no commit.
    private static func resolveStartPoint(repo: String, from: String?) throws -> String {
        let repoPath = (repo as NSString).expandingTildeInPath
        let ref: String
        if let from, !from.isEmpty, !isCommitOID(from),
           (try? run(["-C", repoPath, "show-ref", "--verify", "--quiet", "refs/heads/\(from)"])) != nil {
            ref = "refs/heads/\(from)"
        } else if let from, !from.isEmpty {
            ref = from
        } else {
            ref = "HEAD"
        }
        guard let oid = try? run(["-C", repoPath, "rev-parse", "--verify", "\(ref)^{commit}"])
            .trimmingCharacters(in: .whitespacesAndNewlines),
            isCommitOID(oid) else {
            throw Failure(message: "The base “\(from ?? "HEAD")” could not be resolved.")
        }
        return oid
    }

    /// `git worktree add` reads every other worktree's record first, and dies on one another git is just writing. Many threads
    /// starting in one repository at once meet that now and then; it is over in a moment, so try again rather than make them queue.
    static func retryingUnreadableSibling(attempts: Int = 5, _ add: () throws -> Void, cleanup: () -> Void = {}) throws {
        for attempt in 1...attempts {
            do { return try add() } catch let failure as Failure {
                guard attempt < attempts, failure.message.contains("failed to read"), failure.message.contains("/worktrees/") else { throw failure }
                cleanup()
                usleep(useconds_t(attempt * 50_000))
            }
        }
    }

    /// git writes a new checkout's files one at a time unless told otherwise, and a thread waits for all of them before it starts.
    /// Several workers write them at once; git itself keeps to one for a small checkout, and for files a filter makes.
    /// The person's own `checkout.workers` stands.
    static func parallelCheckout(repo: String) -> [String] {
        guard (try? run(["-C", repo, "config", "--get", "checkout.workers"])) == nil else { return [] }
        return ["-c", "checkout.workers=\(min(8, ProcessInfo.processInfo.activeProcessorCount))"]
    }

    static func addArguments(destination: String, branch: String, from startPoint: String?, checkout: Bool) throws -> [String] {
        guard !FileManager.default.fileExists(atPath: destination) else {
            throw Failure(message: "\(destination) already exists")
        }
        var arguments = ["worktree", "add"]
        if !checkout { arguments.append("--no-checkout") }
        if let startPoint {
            // Worktree forwards the base to `git branch`, which needs an option-like local ref qualified too.
            let startPoint = startPoint.hasPrefix("-") ? "refs/heads/\(startPoint)" : startPoint
            arguments += ["--no-track", "-b", branch, "--", destination, startPoint]
        } else {
            arguments += ["-b", branch, "--", destination]
        }
        return arguments
    }

    /// A new worktree on a branch that already exists (the new thread's Branch picker):
    /// `git worktree add <dest> <branch>`; a remote branch ("origin/x") with no local copy gets one
    /// tracking it (`--track -b x <dest> origin/x`). git refuses a branch another worktree has.
    /// Returns the worktree's path and its local branch.
    public static func addExisting(repo: String, branch: String) throws -> (path: String, branch: String) {
        let repoPath = (repo as NSString).expandingTildeInPath
        let remote = branch.hasPrefix("origin/")
        let local = remote ? String(branch.dropFirst("origin/".count)) : branch
        guard !local.isEmpty, !local.hasPrefix("-"), !local.contains("\0"),
              (try? run(["-C", repoPath, "check-ref-format", "--branch", local])) == local + "\n" else {
            throw Failure(message: "“\(branch)” isn’t a valid branch name.")
        }
        @discardableResult
        func verifyCommitRef(_ ref: String) throws -> String {
            guard (try? run(["-C", repoPath, "symbolic-ref", "--quiet", ref])) == nil else {
                throw Failure(message: "“\(branch)” isn’t a branch.")
            }
            let oid = try run(["-C", repoPath, "show-ref", "--verify", "--hash", ref])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard try run(["-C", repoPath, "cat-file", "-t", oid]).trimmingCharacters(in: .whitespacesAndNewlines) == "commit" else {
                throw Failure(message: "“\(branch)” isn’t a branch.")
            }
            return oid
        }
        let remoteOid = remote ? try verifyCommitRef("refs/remotes/origin/\(local)") : nil
        let destination = destination(repo: repo, branch: local)
        guard !FileManager.default.fileExists(atPath: destination) else { throw Failure(message: "\(destination) already exists") }
        let localRef = "refs/heads/\(local)"
        let hasLocal = try run(["-C", repoPath, "for-each-ref", "--format=%(refname)", localRef])
            .split(separator: "\n").contains { $0.utf8.elementsEqual(localRef.utf8) }
        let expectedOid: String
        if remote, !hasLocal {
            guard (try? run(["-C", repoPath, "symbolic-ref", "--quiet", localRef])) == nil else {
                throw Failure(message: "“\(branch)” isn’t a branch.")
            }
            expectedOid = remoteOid!
            // No cleanup retry: a hook or a concurrent process may own whatever `local`
            // now names, and nothing here proves it is ours. The retry meets the kept
            // branch and refuses loudly instead of deleting a foreign ref.
            try retryingUnreadableSibling {
                try run(["-C", repoPath] + parallelCheckout(repo: repoPath)
                        + ["worktree", "add", "--no-guess-remote", "--track", "-b", local, "--", destination, "refs/remotes/origin/\(local)"])
            }
        } else {
            guard hasLocal else { throw Failure(message: "Branch “\(local)” doesn’t exist.") }
            expectedOid = try verifyCommitRef(localRef)
            // `git worktree add` detaches HEAD when given `refs/heads/<local>`, so pass the short
            // name with `--no-guess-remote` and post-verify attachment to `refs/heads/<local>`
            // at the branch commit (never detached at a same-named tag).
            try retryingUnreadableSibling {
                try run(["-C", repoPath] + parallelCheckout(repo: repoPath) + ["worktree", "add", "--no-guess-remote", "--", destination, local])
            }
        }
        let checkedHead = try? run(["-C", destination, "symbolic-ref", "--quiet", "--no-recurse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let checkedOid = try? run(["-C", destination, "rev-parse", "--verify", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard checkedHead == localRef, checkedOid == expectedOid else {
            // Left in place, never force-removed: a hook or a concurrent writer may have
            // replaced the checkout or the branch, and only the person can sort that out.
            throw Failure(message: "Couldn’t attach the new worktree to branch “\(local)”."
                + " The folder at \(destination) was left in place; remove it before retrying.")
        }
        return (destination, local)
    }

    /// Network git commands (fetch, set-head) give up after this long rather than hanging the
    /// worktree sheet on a dead network or a stalled remote.
    public static let networkTimeout: TimeInterval = 20

    /// The repo's default branch short name ("main"), from the local origin/HEAD symref. When
    /// that is missing it asks the remote (`git remote set-head origin --auto`) only if `network`
    /// is allowed, and otherwise falls back to a local origin/main or origin/master. Nil when
    /// there is no origin.
    public static func defaultBranch(repo: String, network: Bool = true) -> String? {
        let repoPath = (repo as NSString).expandingTildeInPath
        func read() -> String? {
            guard let out = try? run(["-C", repoPath, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]) else {
                return nil
            }
            let full = out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard full.hasPrefix("refs/remotes/origin/"), full != "refs/remotes/origin/HEAD" else { return nil }
            return String(full.dropFirst("refs/remotes/origin/".count))
        }
        if let branch = read() { return branch }
        if network, BranchGit.hasSafeOrigin(cwd: repoPath) {
            _ = try? run(["-C", repoPath, "remote", "set-head", "origin", "--auto"], timeout: networkTimeout)
            if let branch = read() { return branch }
        }
        return ["main", "master"].first { name in
            BranchGit.hasOriginRef(cwd: repoPath, base: name)
        }
    }

    /// Fetch a literal branch, never an option or a refspec; false on failure (offline, no remote).
    public static func fetch(repo: String, branch: String) -> Bool {
        (try? BranchGit.fetchOrigin(cwd: repo, branch: branch, allowOptionLikeName: true)) != nil
    }

    /// A branch the user picked as the base honours Settings ▸ Worktrees ▸ Fetch before creating
    /// as the default does: `origin/<branch>` is fetched first, and a failed fetch leaves the cached
    /// ref. A local branch has nothing to fetch. Blocking (network); call off the main thread.
    public static func fetchPicked(repo: String, base: String, fetchFirst: Bool) {
        guard fetchFirst, base.hasPrefix("origin/") else { return }
        _ = fetch(repo: repo, branch: String(base.dropFirst("origin/".count)))
    }

    /// Whether a base a client sent is a branch `fetchPicked` covers: a local one, which has nothing to fetch, or `origin/<branch>`.
    /// A commit, a tag, `origin/HEAD` or `origin/main~2` is not.
    static func namesBranch(repo: String, base: String) -> Bool {
        let repoPath = (repo as NSString).expandingTildeInPath
        func succeeds(_ arguments: [String]) -> Bool { (try? run(["-C", repoPath] + arguments)) != nil }
        if base.hasPrefix("origin/") { return base != "origin/HEAD" && succeeds(["check-ref-format", "refs/remotes/\(base)"]) }
        return succeeds(["show-ref", "--verify", "--quiet", "refs/heads/\(base)"])
    }

    /// The commit the local branch `branch` names in `repo`, nil when it names none. Fully qualified: a tag
    /// with the same name is never read.
    static func branchTip(repo: String, branch: String) -> String? {
        let repoPath = (repo as NSString).expandingTildeInPath
        guard let tip = try? run(["-C", repoPath, "rev-parse", "--verify", "refs/heads/\(branch)^{commit}"]) else { return nil }
        let oid = tip.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCommitOID(oid) ? oid : nil
    }

    /// Whether the local branch `branch` in `repo` still contains `commit`. Fully qualified and false when
    /// anything is unverifiable.
    static func branchContains(repo: String, branch: String, commit: String) -> Bool {
        guard isCommitOID(commit) else { return false }
        let repoPath = (repo as NSString).expandingTildeInPath
        guard isRepo(repoPath) else { return false }
        return (try? run(["-C", repoPath, "merge-base", "--is-ancestor", commit, "refs/heads/\(branch)"])) != nil
    }

    /// Whether `ancestor` is an ancestor of `commit`, locally. False when anything is
    /// unverifiable; both must be full commit ids.
    static func isAncestor(repo: String, ancestor: String, commit: String) -> Bool {
        guard isCommitOID(ancestor), isCommitOID(commit) else { return false }
        let repoPath = (repo as NSString).expandingTildeInPath
        guard isRepo(repoPath) else { return false }
        return (try? run(["-C", repoPath, "merge-base", "--is-ancestor", ancestor, commit])) != nil
    }

    /// What the owned checkout at `worktree` proves, against the commit it started from and the branch on record.
    struct CheckoutProof: Sendable {
        /// The live branch when the checkout is on its own line (unchanged or renamed), else nil.
        var branch: String?
        var tip: String
        /// Strictly ahead of the recorded start on its own line: the start is an ancestor of the tip, and not it.
        var ahead: Bool
        /// The checkout is detached or switched away from its recorded branch: holds without releasing.
        var mismatched: Bool
    }

    /// The live state of the owned checkout at `worktree`. The anchor is the checkout itself, never a branch name,
    /// and every branch read is fully qualified, so a tag with the same name is never evidence. A rename (the live
    /// branch differs and the recorded one is gone) stays on its own line; a switch (the recorded branch is still
    /// alive elsewhere) or a detached head does not, and unrelated history never counts as ahead. A rename needs
    /// positive evidence — git's own rename record for this exact pair — or the checkout is unverifiable. Local only, no
    /// fetch. Nil when anything is unverifiable (not our checkout, unknown start, broken branch, unproven line).
    static func verifyCheckout(repo: String, worktree: String, startCommit: String, recordedBranch: String) -> CheckoutProof? {
        guard isCommitOID(startCommit),
              (try? containsCheckout(repo: repo, checkout: worktree)) == true,
              let branchOut = try? run(["-C", worktree, "branch", "--show-current"]),
              let tipOut = try? run(["-C", worktree, "rev-parse", "HEAD"]) else { return nil }
        let tip = tipOut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCommitOID(tip) else { return nil }
        func exists(_ branch: String) -> Bool {
            (try? run(["-C", worktree, "show-ref", "--verify", "--quiet", "refs/heads/\(branch)"])) != nil
        }
        let live = branchOut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !live.isEmpty else { return CheckoutProof(branch: nil, tip: tip, ahead: false, mismatched: true) }
        guard exists(live) else { return nil }
        if live != recordedBranch, exists(recordedBranch) {
            return CheckoutProof(branch: nil, tip: tip, ahead: false, mismatched: true)
        }
        // The recorded branch is gone: only git's own rename record for this exact pair
        // counts as a rename. A same-base unrelated branch plus deleting the original
        // shares our start but never proves continuity — that holds instead of releasing
        // followers. (Non-English locales word this entry differently, so a genuine
        // rename there holds safely instead of releasing.)
        if live != recordedBranch {
            let entry = "Branch: renamed refs/heads/\(recordedBranch) to refs/heads/\(live)"
            guard let log = try? run(["-C", worktree, "log", "-g", "--format=%gs", "refs/heads/\(live)"]),
                  log.components(separatedBy: "\n").contains(entry) else { return nil }
        }
        let ahead = tip != startCommit
            && (try? run(["-C", worktree, "merge-base", "--is-ancestor", startCommit, tip])) != nil
        return CheckoutProof(branch: live, tip: tip, ahead: ahead, mismatched: false)
    }

    /// The current branch of the primary checkout ("feat/x"), or nil when
    /// detached.
    public static func currentBranch(repo: String) -> String? {
        guard let out = try? run(["-C", (repo as NSString).expandingTildeInPath, "branch", "--show-current"]) else {
            return nil
        }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The resolved start point for a new worktree, per the user's settings.
    public struct BaseResolution: Equatable {
        /// Passed to `add(from:)`; nil = git's HEAD default.
        public var startPoint: String?
        /// What the sheet's base field shows ("origin/main", "feat/x").
        public var display: String
        /// Freshness/provenance note for the sheet ("fetched just now").
        public var note: String
        public init(startPoint: String?, display: String, note: String) {
            self.startPoint = startPoint
            self.display = display
            self.note = note
        }
    }

    /// Resolve the base per Settings ▸ Worktrees. `fresh` wants the remote
    /// default branch (fetched first when enabled) and degrades gracefully:
    /// fetch failure falls back to the cached ref, a repo with no origin
    /// falls back to the current branch — always disclosed in `note`.
    /// A project's default base (`Space.worktreeBase`) outranks the mode: it is the start point
    /// as it is, fetched first like a picked branch. A branch that no longer exists is not
    /// replaced: `add` fails on it, so the thread never quietly starts somewhere else.
    /// `fetchesAtStart` answers a form from the cached refs and leaves the fetch to the thread's start: only an unrecorded
    /// default branch is still asked of the remote.
    /// Blocking (network); call off the main thread.
    public static func resolveBase(repo: String, mode: WorktreeBaseMode, fetchFirst: Bool, projectBase: String?,
                                   fetchesAtStart: Bool = false) -> BaseResolution {
        if let projectBase {
            let note = !projectBase.hasPrefix("origin/") ? "project default"
                : !fetchFirst ? "project default · cached"
                : fetchesAtStart ? "project default · fetched when the thread starts"
                : fetch(repo: repo, branch: String(projectBase.dropFirst("origin/".count))) ? "project default · fetched just now"
                : "project default · cached — fetch failed"
            return BaseResolution(startPoint: projectBase, display: projectBase, note: note)
        }
        switch mode {
        case .head:
            let branch = currentBranch(repo: repo)
            return BaseResolution(
                startPoint: nil,
                display: branch ?? "HEAD",
                note: "current branch of the checkout"
            )
        case .fresh:
            // With fetching off, never touch the network to find the default branch either.
            guard let branch = defaultBranch(repo: repo, network: fetchFirst) else {
                let current = currentBranch(repo: repo)
                return BaseResolution(
                    startPoint: nil,
                    display: current ?? "HEAD",
                    note: "no origin — using the current branch"
                )
            }
            let note: String
            if fetchFirst, fetchesAtStart {
                note = "fetched when the thread starts"
            } else if fetchFirst {
                note = fetch(repo: repo, branch: branch)
                    ? "fetched just now"
                    : "cached — fetch failed"
            } else {
                note = "cached — fetch disabled in settings"
            }
            return BaseResolution(startPoint: "origin/\(branch)", display: "origin/\(branch)", note: note)
        }
    }

    /// Work that would be lost with the worktree — uncommitted changes plus
    /// commits reachable from nowhere else — as a human warning ("2
    /// uncommitted changes and 1 commit only on this branch"), nil when the
    /// worktree is clean and fully reconciled (or unreadable: a missing
    /// directory has nothing to lose).
    public static func unreconciledWork(worktree: String, branch: String, mergedHead: String? = nil) -> String? {
        guard let status = try? run(["-C", worktree, "status", "--porcelain"]) else { return nil }
        let dirty = status.split(separator: "\n").count
        let unpushed = (try? unreconciledCommitCount(
            worktree: worktree, branch: branch, otherBranchesKeep: true, mergedHead: mergedHead
        )) ?? 0
        var parts: [String] = []
        if dirty > 0 { parts.append("\(dirty) uncommitted change\(dirty == 1 ? "" : "s")") }
        if unpushed > 0 { parts.append("\(unpushed) commit\(unpushed == 1 ? "" : "s") only on this branch") }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// Destructive remote operations must not treat a failed probe as a clean checkout. A paired
    /// Mac counts every commit no remote has; `otherBranchesKeep` (this Mac's own app) spares
    /// commits another local branch reaches too (`unreconciledWork`), in its words. `branch` is ""
    /// for a detached HEAD. `mergedHead` is a merged pull request's head commit SHA, which spares
    /// commits already merged via squash even after the remote branch is deleted.
    public static func checkedUnreconciledWork(
        worktree: String, branch: String, otherBranchesKeep: Bool = false, mergedHead: String? = nil
    ) throws -> String? {
        let status = try run(["-C", worktree, "status", "--porcelain"])
        let unpushed = try unreconciledCommitCount(
            worktree: worktree, branch: branch, otherBranchesKeep: otherBranchesKeep, mergedHead: mergedHead
        )
        var parts: [String] = []
        let dirty = status.split(separator: "\n").count
        if dirty > 0 { parts.append("\(dirty) uncommitted change\(dirty == 1 ? "" : "s")") }
        let here = branch.isEmpty ? "on no branch or remote" : "only on this branch"
        if unpushed > 0 { parts.append("\(unpushed) commit\(unpushed == 1 ? "" : "s") \(otherBranchesKeep ? here : "not on a remote")") }
        if branch.isEmpty {
            // `rebase --autostash` holds the changes it took in the checkout's git directory, which goes with it.
            let gitDir = try run(["-C", worktree, "rev-parse", "--absolute-git-dir"]).trimmingCharacters(in: .newlines)
            if ["rebase-merge/autostash", "rebase-apply/autostash"].contains(where: { FileManager.default.fileExists(atPath: gitDir + "/" + $0) }) {
                parts.append("changes the unfinished rebase set aside")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// Commits on HEAD not reachable from `kept` refs, sparing commits already merged in
    /// `mergedHead` or patch-equivalent (`git cherry`) to commits on the repo's default branch.
    private static func unreconciledCommitCount(
        worktree: String, branch: String, otherBranchesKeep: Bool, mergedHead: String?
    ) throws -> Int {
        var kept = otherBranchesKeep ? ["--exclude=\(branch)", "--branches", "--remotes"] : ["--remotes"]
        if let mergedHead, !mergedHead.isEmpty, mergedHead.allSatisfy(\.isHexDigit),
           (try? run(["-C", worktree, "rev-parse", "--verify", "--quiet", "\(mergedHead)^{commit}"])) != nil {
            kept.append(mergedHead)
        }
        let countText = try run(["-C", worktree, "rev-list", "--count", "HEAD", "--not"] + kept)
        guard let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure(message: "Could not verify commits on the remote")
        }
        guard count > 0 else { return 0 }
        return countAfterCherryCheck(
            worktree: worktree, branch: branch, kept: kept,
            otherBranchesKeep: otherBranchesKeep, fallbackCount: count
        )
    }

    /// Drops commits from the unpushed set whose patch already landed on the default branch
    /// (e.g. cherry-picked, rebased, or single-commit squashed). Never inspects local branches
    /// when `otherBranchesKeep` is false.
    private static func countAfterCherryCheck(
        worktree: String, branch: String, kept: [String], otherBranchesKeep: Bool, fallbackCount: Int
    ) -> Int {
        var targets: [String] = []
        if let def = defaultBranch(repo: worktree, network: false) {
            targets.append("refs/remotes/origin/\(def)")
            if otherBranchesKeep, def != branch { targets.append("refs/heads/\(def)") }
        } else if otherBranchesKeep {
            for name in ["main", "master"] where name != branch {
                targets.append("refs/heads/\(name)")
            }
        }
        guard !targets.isEmpty,
              let list = try? run(["-C", worktree, "rev-list", "HEAD", "--not"] + kept) else {
            return fallbackCount
        }
        var remaining = Set(list.split(separator: "\n").map(String.init))
        for target in targets where !remaining.isEmpty {
            guard (try? run(["-C", worktree, "rev-parse", "--verify", "--quiet", "\(target)^{commit}"])) != nil,
                  let base = try? run(["-C", worktree, "merge-base", target, "HEAD"])
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !base.isEmpty,
                  let ahead = (try? run(["-C", worktree, "rev-list", "--count", "\(base)..\(target)"]))
                      .flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                  ahead <= 500,
                  let cherry = try? run(["-C", worktree, "cherry", target, "HEAD"]) else { continue }
            for line in cherry.split(separator: "\n") where line.hasPrefix("- ") {
                remaining.remove(String(line.dropFirst(2)))
            }
        }
        return remaining.count
    }

    static func isCommitOID(_ value: String) -> Bool {
        (value.count == 40 || value.count == 64) && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// A pinned review never resets, fetches into or publishes the worker's branch.
    static func verifyReviewHead(worktree: String, expected: String) throws {
        let actual = try run(["-C", worktree, "rev-parse", "--verify", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCommitOID(expected), actual == expected else {
            throw Failure(message: "Review checkout HEAD \(actual) differs from PR head \(expected). No review credited.")
        }
    }

    /// Why closing a merged pull request's worktree would lose work: uncommitted changes, or
    /// commits no remote has when HEAD isn't the pull request's head (`pushedHead`). Nil when safe.
    public static func closeBlocker(worktree: String, pushedHead: String) throws -> String? {
        let dirty = try run(["-C", worktree, "status", "--porcelain"]).split(separator: "\n").count
        if dirty > 0 { return "\(dirty) uncommitted change\(dirty == 1 ? "" : "s")" }
        let head = try run(["-C", worktree, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard head != pushedHead else { return nil }
        // A squash merge leaves the branch's commits off main; the remote branch (or GitHub's head) still has them.
        let count = try run(["-C", worktree, "rev-list", "--count", "HEAD", "--not", "--remotes"])
        guard let unpushed = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure(message: "Could not verify commits on the remote")
        }
        return unpushed > 0 ? "\(unpushed) unpushed commit\(unpushed == 1 ? "" : "s")" : nil
    }

    public static func deletionFingerprint(worktree: String) throws -> String {
        try deletionFingerprint(worktree: worktree, originalPath: nil)
    }

    private static func deletionFingerprint(worktree: String, originalPath: String?) throws -> String {
        let identity = try identity(at: worktree, allowDetached: true)
        var digest = SHA256()
        func add(_ value: String) { digest.update(data: Data((value + "\0").utf8)) }
        add(identity.repo); add(originalPath ?? identity.path); add(identity.branch)
        add(try run(["-C", worktree, "rev-parse", "HEAD"]))
        let staged = try run(["-C", worktree, "ls-files", "--stage", "-z"])
        add(staged)
        add(try run(["-C", worktree, "status", "--porcelain=v1", "-z", "--untracked-files=all"]))
        // Match status's ignore rules; tracked files are still included.
        let files = try run(["-C", worktree, "ls-files", "--cached", "--others", "--exclude-standard", "-z"])
        for file in Set(files.split(separator: "\0").map(String.init)).sorted() {
            add(file)
            let path = URL(fileURLWithPath: worktree).appendingPathComponent(file)
            let attributes: [FileAttributeKey: Any]
            do { attributes = try FileManager.default.attributesOfItem(atPath: path.path) }
            catch CocoaError.fileReadNoSuchFile { add("deleted"); continue }
            guard let type = attributes[.type] as? FileAttributeType else {
                throw Failure(message: "Cannot inspect checkout file", contentBlocked: true)
            }
            add(type.rawValue)
            add(String(describing: attributes[.posixPermissions]))
            if type == .typeSymbolicLink {
                add(try FileManager.default.destinationOfSymbolicLink(atPath: path.path))
            } else if type == .typeRegular {
                let handle = try FileHandle(forReadingFrom: path)
                defer { try? handle.close() }
                while let bytes = try handle.read(upToCount: 256 * 1024), !bytes.isEmpty { digest.update(data: bytes) }
            } else if type == .typeDirectory, try isEmptySubmodule(file, staged: staged, worktree: worktree) {
                add("submodule")
            } else {
                throw Failure(message: "Cannot safely fingerprint nested repository or special file: \(file)", contentBlocked: true)
            }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `file` is a submodule that was never checked out here, so removing the worktree loses
    /// nothing. One with files, or whose git folder this worktree still keeps (after `submodule
    /// deinit`), can hold work that the outer status does not show, and throws.
    private static func isEmptySubmodule(_ file: String, staged: String, worktree: String) throws -> Bool {
        // `ls-files --stage`: "<mode> <object> <stage>\t<path>"; 160000 is a submodule.
        guard staged.split(separator: "\0").contains(where: { $0.hasPrefix("160000 ") && $0.hasSuffix("\t\(file)") }) else { return false }
        let gitDirectory = try run(["-C", worktree, "rev-parse", "--path-format=absolute", "--git-dir"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = URL(fileURLWithPath: worktree).appendingPathComponent(file)
        guard try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty,
              !FileManager.default.fileExists(atPath: gitDirectory + "/modules") else {
            throw Failure(message: "The submodule \(file) is checked out in this worktree, so it was kept: removing it could lose work inside the submodule.", contentBlocked: true)
        }
        return true
    }

    public static func verifyIdentity(worktree: String, repo: String, branch: String) throws {
        // An expected branch of "" is a detached checkout being deleted.
        let current = try identity(at: worktree, allowDetached: branch.isEmpty)
        let expectedRepo = try primaryCheckout(at: repo)
        guard current.repo == expectedRepo, current.branch == branch else {
            throw Failure(message: "Checkout repository or branch changed. Checkout was kept.")
        }
    }

    /// Automatic cleanup is not a user's confirmation to discard files.
    /// Capture BEFORE checking safety; never adopt a later checkout as the baseline.
    struct AutomaticClose: Sendable {
        let repo: String
        let path: String
        let branch: String
        let pushedHead: String
        enum Policy: Sendable { case orchestrator, mergedPullRequest }
        let policy: Policy
        private let fingerprint: String
        let workerIdentity: String?
        private let metadata: String
        private let registration: [FileIdentity]
        private let tip: String
        private let lifetime: ClosedRange<Date>?
        private let outputs: WorkerOutputs?
        private let buildRoot: String

        private static func inventory(_ path: String, lifetime: ClosedRange<Date>?, buildRoot: String) throws -> WorkerOutputs? {
            let ignored = try run(["-C", path, "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"])
            guard !ignored.isEmpty else { return nil }
            guard let lifetime else { throw Failure(message: "Checkout changed or contains ignored files.", contentBlocked: true) }
            let tracked = try run(["-C", path, "ls-files", "--cached", "-z"])
            return try WorkerOutputs(path: path, ignored: ignored, tracked: Set(tracked.split(separator: "\0").map(String.init)), lifetime: lifetime, buildRoot: buildRoot)
        }

        /// A newly created checkout can have exactly the same branch, HEAD and bytes.
        fileprivate struct FileIdentity: Equatable, Sendable {
            let device: UInt64
            let inode: UInt64
            let created: Date

            init(_ path: String, type: FileAttributeType) throws {
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                guard attributes[.type] as? FileAttributeType == type,
                      let device = attributes[.systemNumber] as? NSNumber,
                      let inode = attributes[.systemFileNumber] as? NSNumber,
                      let created = attributes[.creationDate] as? Date else {
                    throw Failure(message: "Cannot verify checkout registration.")
                }
                self.device = device.uint64Value
                self.inode = inode.uint64Value
                self.created = created
            }
        }

        /// Stored with the worker before its first turn. Never reconstructed
        /// from an old agent's timestamps, branch name or start commit.
        static func creationIdentity(repo: String, path: String, branch: String) throws -> String {
            try creationIdentity(repo: repo, path: path, branch: branch, reserved: FileIdentity(path, type: .typeDirectory))
        }

        fileprivate static func creationIdentity(repo: String, path: String, branch: String, reserved: FileIdentity) throws -> String {
            try verifyIdentity(worktree: path, repo: repo, branch: branch)
            let metadata = try metadataPath(repo: repo, path: path)
            let files = try registration(at: path, registered: path, metadata: metadata)
            guard files.first == reserved else { throw Failure(message: "Worker checkout replaced during creation.") }
            return digest(path: path, branch: branch, metadata: metadata, files: files)
        }

        private static func digest(path: String, branch: String, metadata: String, files: [FileIdentity]) -> String {
            var fields = [PiHome.canonical(path), branch, metadata]
            for file in files {
                fields += [String(file.device), String(file.inode), String(file.created.timeIntervalSinceReferenceDate.bitPattern)]
            }
            return SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
        }

        private static func metadataPath(repo: String, path: String) throws -> String {
            let common = try run(["-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmingCharacters(in: .newlines)
            let raw = try run(["-C", path, "rev-parse", "--absolute-git-dir"]).trimmingCharacters(in: .newlines)
            let metadata = PiHome.canonical(raw)
            guard (metadata as NSString).deletingLastPathComponent == PiHome.canonical(common) + "/worktrees" else {
                throw Failure(message: "Unverified checkout registration directory.")
            }
            return metadata
        }

        private static func registration(at path: String, registered: String, metadata: String) throws -> [FileIdentity] {
            let directory = try FileIdentity(path, type: .typeDirectory)
            let pointer = try FileIdentity(path + "/.git", type: .typeRegular)
            let live = try run(["-C", path, "rev-parse", "--absolute-git-dir"]).trimmingCharacters(in: .newlines)
            guard PiHome.canonical(live) == metadata else { throw Failure(message: "Registration changed.") }
            let back = try String(contentsOfFile: metadata + "/gitdir", encoding: .utf8).trimmingCharacters(in: .newlines)
            guard PiHome.canonical(back) == PiHome.canonical(registered + "/.git"),
                  !["locked", "MERGE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "CHERRY_PICK_HEAD", "REVERT_HEAD",
                    "BISECT_START", "index.lock"].contains(where: { FileManager.default.fileExists(atPath: metadata + "/" + $0) })
            else { throw Failure(message: "Checkout registration changed or Git operation in progress.") }
            return [directory, pointer, try FileIdentity(metadata, type: .typeDirectory)]
        }

        init(repo: String, path: String, branch: String, pushedHead: String, policy: Policy,
             createdBefore: Date? = nil, createdAfter: Date? = nil, workerIdentity: String? = nil) throws {
            guard !branch.isEmpty, path.hasPrefix("/") else { throw Failure(message: "Unknown checkout identity.") }
            self.policy = policy
            self.repo = repo
            self.path = path
            self.branch = branch
            self.pushedHead = pushedHead
            try verifyIdentity(worktree: path, repo: repo, branch: branch)
            metadata = try Self.metadataPath(repo: repo, path: path)
            let registration = try Self.registration(at: path, registered: path, metadata: metadata)
            self.registration = registration
            self.workerIdentity = workerIdentity
            if policy == .orchestrator {
                guard workerIdentity == Self.digest(path: path, branch: branch, metadata: metadata, files: registration),
                      registration.first?.device == registration.last?.device else {
                    throw Failure(message: "Missing or changed worker checkout identity.")
                }
            }
            if let createdAfter, registration.contains(where: { $0.created < createdAfter }) {
                throw Failure(message: "Checkout predates this assignment.")
            }
            if let createdBefore, registration.contains(where: { $0.created > createdBefore }) {
                throw Failure(message: "Checkout replaced after the worker finished.")
            }
            lifetime = policy == .orchestrator ? createdBefore.map { registration[0].created...$0 } : nil
            buildRoot = PiHome.canonical(path)
            outputs = try Self.inventory(path, lifetime: lifetime, buildRoot: buildRoot)
            tip = try run(["-C", path, "rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
            fingerprint = try deletionFingerprint(worktree: path, originalPath: path)
            try validate()
        }

        func validate() throws { try validate(at: path) }

        private func validate(at path: String) throws {
            try verifyIdentity(worktree: path, repo: repo, branch: branch)
            guard try Self.registration(at: path, registered: self.path, metadata: metadata) == registration else {
                throw Failure(message: "Checkout was replaced.")
            }
            let root = try run(["-C", path, "rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines)
            guard PiHome.canonical(root) == PiHome.canonical(path) else { throw Failure(message: "Not a checkout root.") }
            // A stable fingerprint can include dirty files hidden from status. Only
            // ordinary cached entries (H) are eligible: -v lowercases assume-unchanged,
            // and skip-worktree entries are S/s, including sparse checkouts.
            let entries = try run(["-C", path, "ls-files", "-v", "-z"])
            guard entries.split(separator: "\0").allSatisfy({ $0.hasPrefix("H ") }) else {
                throw Failure(message: "Cannot verify hidden or nonstandard index entries.", contentBlocked: true)
            }
            let reason = switch policy {
            case .orchestrator: try OrchestratorDesk.closeBlocker(worktree: path, branch: branch, pushedHead: pushedHead)
            case .mergedPullRequest: try GitWorktree.closeBlocker(worktree: path, pushedHead: pushedHead)
            }
            if let reason { throw Failure(message: reason, contentBlocked: true) }
            if policy == .orchestrator, tip != pushedHead {
                // Patch equivalence cannot establish that a worker commit survives.
                let unique = try run(["-C", path, "rev-list", "--count", "HEAD", "--not",
                                      "--exclude=" + branch, "--branches", "--remotes"])
                guard unique == "0\n" else { throw Failure(message: "The worker has unique commits.", contentBlocked: true) }
            }
            // Git can hide untracked files by configuration, and worktree remove
            // can discard ignored files even without --force.
            guard try run(["-C", path, "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=none"]).isEmpty,
                  try deletionFingerprint(worktree: path, originalPath: self.path) == fingerprint,
                  try Self.inventory(path, lifetime: lifetime, buildRoot: buildRoot) == outputs,
                  try Self.registration(at: path, registered: self.path, metadata: metadata) == registration else {
                throw Failure(message: "Checkout changed or contains ignored files.")
            }
        }

        /// An ignored file can arrive even inside Git's unforced removal. Move
        /// the entire checkout and its private admin directory into one recoverable
        /// bundle. No recursive delete, ref mutation, or repository-wide prune.
        private func preserveWorker(trash: ChangesService.Trash) throws {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            let bundle = parent.appendingPathComponent("Retired worker " + UUID().uuidString)
            let checkout = bundle.appendingPathComponent("checkout").path
            let admin = bundle.appendingPathComponent("registration").path
            guard mkdir(bundle.path, 0o700) == 0 else { throw Failure(message: "Cannot reserve recovery directory.") }
            var movedCheckout = false, movedAdmin = false
            do {
                guard renamex_np(path, checkout, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure(message: "Cannot preserve worker checkout.")
                }
                movedCheckout = true
                // Validate what the rename actually captured. A new occupant at
                // the original name is never a target, including during rollback.
                try validate(at: checkout)
                guard !FileManager.default.fileExists(atPath: path),
                      renamex_np(metadata, admin, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure(message: "Cannot preserve checkout registration.")
                }
                movedAdmin = true
                guard try FileIdentity(admin, type: .typeDirectory) == registration.last,
                      try FileIdentity(checkout, type: .typeDirectory) == registration.first,
                      !FileManager.default.fileExists(atPath: path) else {
                    throw Failure(message: "Checkout or registration changed during retirement.")
                }
                try trash(bundle)
            } catch {
                let restoredAdmin = !movedAdmin || renamex_np(admin, metadata, UInt32(RENAME_EXCL)) == 0
                let restoredCheckout = !movedCheckout || renamex_np(checkout, path, UInt32(RENAME_EXCL)) == 0
                guard restoredAdmin, restoredCheckout else {
                    throw Failure(message: "Recovery interrupted. Inspect " + bundle.path)
                }
                _ = rmdir(bundle.path)
                throw error
            }
        }

        func remove(trash: ChangesService.Trash? = nil, verifyUnused: @MainActor @Sendable () async throws -> Void) async throws -> String? {
            try validate()
            try await verifyUnused()
            // Session checks suspend and can race a replacement or new ignored files.
            try validate()
            if policy == .orchestrator {
                guard let trash else { throw Failure(message: "No recoverable checkout storage.") }
                try await verifyUnused()
                try preserveWorker(trash: trash)
                // Git has no atomic delete conditioned on ref incarnation AND
                // checkout occupancy. Even an expected OID admits same-tip reuse.
                return branch
            }
            // The independent, opt-in PR observer keeps its existing behavior.
            try run(["-C", repo, "worktree", "remove", path])
            guard (try? run(["-C", repo, "rev-parse", "--verify", "refs/heads/" + branch])) == tip + "\n" else { return branch }
            // Let Git decline branch deletion when it cannot prove the merge.
            do { try run(["-C", repo, "branch", "-d", "--", branch]); return nil }
            catch { return branch }
        }
    }

    /// Remove the confirmed checkout and its original branch, if it still exists.
    /// A checkout switched after merging keeps its new branch. The loss checks count only the
    /// checkout's HEAD, so an original branch the checkout has left is deleted only when another
    /// branch or a remote holds all its commits. Returns that branch's name when it was kept.
    @discardableResult
    public static func remove(repo: String, branch: String, worktree: String? = nil, fingerprint: String? = nil, checkoutBranch: String? = nil) throws -> String? {
        let path = worktree ?? existingDestination(repo: repo, branch: branch)
        try verifyIdentity(worktree: path, repo: repo, branch: checkoutBranch ?? branch)
        if let fingerprint, try deletionFingerprint(worktree: path) != fingerprint {
            throw Failure(message: "Checkout contents changed. Checkout was kept.")
        }
        let repoPath = (repo as NSString).expandingTildeInPath
        try run([
            "-C", repoPath, "worktree", "remove", "--force",
            path,
        ])
        let branches = try run(["-C", repoPath, "for-each-ref", "--format=%(refname)", "refs/heads/"])
        if branches.split(separator: "\n").contains(Substring("refs/heads/\(branch)")) {
            if let checkoutBranch, checkoutBranch != branch {
                // A count that can't be read keeps the branch too.
                let count = try? run(["-C", repoPath, "rev-list", "--count", "refs/heads/\(branch)",
                                      "--not", "--exclude=\(branch)", "--branches", "--remotes"])
                if count?.trimmingCharacters(in: .whitespacesAndNewlines) != "0" { return branch }
            }
            try run(["-C", repoPath, "branch", "-D", "--", branch])
        }
        return nil
    }

    /// What the person is told when `remove` keeps a branch.
    public static func keptBranchNote(_ branch: String) -> String {
        "Kept the local branch \(branch): Shepherd found no other branch or remote holding all its commits."
    }

    /// Run git, returning stdout; nonzero exit throws stderr as `Failure`.
    /// Prompting is disabled so network commands (fetch, set-head) fail fast
    /// instead of hanging a non-TTY child on a credential prompt; `timeout`
    /// terminates a command that still hangs (a stalled connection).
    @discardableResult
    private static func run(_ arguments: [String], timeout: TimeInterval? = nil) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // What can run a hook, filter or helper gets the person's PATH. The quick reads stay as they are:
        // some run on main, and the first read of that PATH waits for a login shell.
        if !Set(arguments).isDisjoint(with: ["add", "remove", "status", "fetch", "set-head"]), let path = LoginShell.path {
            environment["PATH"] = path
        }
        let result: BoundedCommand.Result
        do {
            // Bounded so cancellation or app quit can stop it; generous because a big repository's
            // `worktree add` or status legitimately takes minutes and was never cut short before.
            result = try BoundedCommand.run(["/usr/bin/git"] + arguments, environment: environment, timeout: timeout ?? 600)
        } catch {
            throw Failure(message: "git stopped: \(error)")
        }
        guard result.status == 0 else {
            // Progress first, the failure last: keep the tail git actually failed with, not 4,096 bytes
            // of "Updating files: NN%" redraws (the record this lands in clips at 4,096 bytes).
            let detail = GitOutputText.failure(String(decoding: result.errors, as: UTF8.self))
            throw Failure(message: detail.isEmpty ? "git \(arguments.joined(separator: " ")) failed" : detail)
        }
        return String(decoding: result.output, as: UTF8.self)
    }
}

/// What a new worktree branches from (Settings ▸ Worktrees).
public enum WorktreeBaseMode: String, CaseIterable, Codable, Sendable {
    /// The remote default branch (origin/<default>), fetched first when
    /// enabled — a clean start matching the remote.
    case fresh
    /// The primary checkout's current branch — stacks on in-progress work.
    case head
}
