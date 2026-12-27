import Foundation
import ShepherdProtocol

/// The branch card's git changes in an agent's checkout, each on the person's click (docs/rules.md
/// "Only these paths mutate repositories"): Commit (the ticked files only, or Amend the last
/// commit), Push (never forced), Update from the base (fetch, then rebase or merge; a conflict
/// stops and Abort restores the branch), Switch branch, New branch from here and Rename branch. Every name reaches git only after `check-ref-format --branch`, never as an
/// option. Blocking; call off the main thread.
public enum BranchGit {
    public struct Failure: Error, LocalizedError, Equatable {
        public var message: String
        public var errorDescription: String? { message }
        public init(message: String) { self.message = message }
        var timedOut = false
    }

    /// For what runs hooks or rewrites the tree: commit, rebase, merge and switch.
    @TaskLocal static var writeTimeout: TimeInterval = 600

    /// A device's Update instead: it waits 150 s for the answer and drops its connection after that
    /// (`RemoteHostClient.agentQuery`), so this leaves room for the 20 s fetch before it.
    @TaskLocal static var deviceUpdateTimeout: TimeInterval = 100

    /// A rebase or merge stopped on conflicts: which, how far a rebase got, and the files both sides changed.
    public struct Conflict: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case rebase, merge }
        public var kind: Kind
        /// A rebase's commit it stopped at and how many it replays.
        public var step: Int?
        public var steps: Int?
        public var files: [String]

        public init(kind: Kind, step: Int? = nil, steps: Int? = nil, files: [String]) {
            self.kind = kind
            self.step = step
            self.steps = steps
            self.files = files
        }
    }

    public enum Update: Equatable, Sendable {
        case done
        case conflict(Conflict)
    }

    // MARK: Reading

    /// A rebase or merge stopped in this checkout, else nil.
    public static func conflict(cwd: String) -> Conflict? {
        func exists(_ gitPath: String) -> String? {
            guard let path = try? git(["rev-parse", "--path-format=absolute", "--git-path", gitPath], cwd: cwd),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return path
        }
        let files = ((try? git(["diff", "--name-only", "--diff-filter=U", "-z"], cwd: cwd)) ?? "")
            .split(separator: "\0").map(String.init)
        if let dir = exists("rebase-merge") ?? exists("rebase-apply") {
            func number(_ names: [String]) -> Int? {
                names.lazy.compactMap { try? String(contentsOfFile: dir + "/" + $0, encoding: .utf8) }
                    .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.first
            }
            return Conflict(kind: .rebase, step: number(["msgnum", "next"]), steps: number(["end", "last"]), files: files)
        }
        if exists("MERGE_HEAD") != nil { return Conflict(kind: .merge, files: files) }
        return nil
    }

    /// Why Amend can't replace the last commit, else nil: there is none, or a rebase or merge is stopped.
    public static func amendBlocked(cwd: String) -> String? {
        guard (try? git(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], cwd: cwd)) != nil else { return "There’s no commit to amend yet." }
        if conflict(cwd: cwd) != nil { return "A rebase or merge is in progress." }
        return nil
    }

    /// The remote-tracking ref that already has the last commit ("origin/agent/x"), else nil.
    /// Amending it makes the branch differ from that ref, so a push afterwards is refused.
    public static func pushedTo(cwd: String) -> String? {
        let remotes = (try? git(["branch", "--remotes", "--contains", "HEAD", "--format=%(refname:short)"], cwd: cwd)) ?? ""
        return remotes.split(separator: "\n").map(String.init).first { !$0.hasSuffix("/HEAD") }
    }

    /// A name git takes as a new branch, else why not.
    public static func invalidName(_ name: String, cwd: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Name the branch." }
        if name.hasPrefix("-") || (try? git(["check-ref-format", "--branch", name], cwd: cwd)) == nil {
            return "“\(name)” isn’t a valid branch name."
        }
        if (try? git(["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], cwd: cwd)) != nil {
            return "A branch named “\(name)” already exists."
        }
        return nil
    }

    // MARK: Changing

    /// `git push -u origin refs/heads/<b>:refs/heads/<b>`: never forced, so a diverged remote refuses.
    /// A rejection after the branch was rewritten here (amended after it was pushed) says so.
    public static func push(cwd: String, branch: String) throws {
        try checkName(branch, cwd: cwd)
        do {
            try git(["push", "--no-progress", "--set-upstream", "origin", "refs/heads/\(branch):refs/heads/\(branch)"], cwd: cwd, timeout: 120)
        } catch {
            guard rewrittenAfterPush(cwd: cwd, branch: branch) else { throw error }
            throw Failure(message: "\(branch) was amended after it was pushed; push with --force-with-lease in a terminal if you mean to replace it.")
        }
    }

    /// origin's copy of `branch` was once this branch's tip and HEAD has moved off it (an amend or
    /// reset here), rather than someone else pushing to it.
    public static func rewrittenAfterPush(cwd: String, branch: String) -> Bool {
        guard let remote = try? git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"], cwd: cwd),
              (try? git(["merge-base", "--is-ancestor", remote, "HEAD"], cwd: cwd)) == nil,
              let tips = try? git(["reflog", "--format=%H", "refs/heads/\(branch)"], cwd: cwd) else { return false }
        return tips.split(separator: "\n").contains { $0 == remote }
    }

    /// `git commit --only -- <paths>`: the ticked files as they are now, whatever else is staged
    /// stays staged. `amend` replaces the last commit instead (`amendBlocked` must be nil; with no
    /// paths only the message changes). Returns the new commit's short id.
    @discardableResult
    public static func commit(cwd: String, paths: [String], message: String, amend: Bool) throws -> String {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is in progress here. Finish or abort it first.") }
        if amend, let reason = amendBlocked(cwd: cwd) { throw Failure(message: reason) }
        guard amend || !paths.isEmpty else { throw Failure(message: "Choose at least one file.") }
        guard paths.allSatisfy(ReviewCommitGit.isSafePath) else { throw Failure(message: "A file’s path is outside the repository.") }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(message: "Write a commit message.") }
        // New files join the index as intent-to-add so `--only` takes them; a failed commit takes that back.
        let untracked = paths.isEmpty ? [] : try git(["--literal-pathspecs", "ls-files", "-z", "--others", "--"] + paths, cwd: cwd)
            .split(separator: "\0").map(String.init)
        if !untracked.isEmpty { try git(["--literal-pathspecs", "add", "-N", "--"] + untracked, cwd: cwd) }
        do {
            try git(["--literal-pathspecs", "commit", "-q", "-m", message] + (amend ? ["--amend"] : []) + ["--only", "--"] + paths, cwd: cwd, timeout: writeTimeout)
        } catch {
            if !untracked.isEmpty { _ = try? git(["--literal-pathspecs", "reset", "-q", "--"] + untracked, cwd: cwd) }
            throw error
        }
        return try git(["rev-parse", "--short", "HEAD"], cwd: cwd)
    }

    /// Whether this checkout holds a copy of origin's `base`, fetched now or before.
    public static func hasOriginRef(cwd: String, base: String) -> Bool {
        (try? git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(base)"], cwd: cwd)) != nil
    }

    /// Fetch `base` from origin (best effort: offline keeps the cached ref), then rebase or merge
    /// HEAD onto it. With `requiresFetch`, for a caller that has promised a fetch and can't say it failed, a failed fetch of a base
    /// origin has is thrown before anything is rewritten. A dirty tree is refused first so nothing of the person's is rewritten; a
    /// conflict leaves git stopped for Abort, the editor or the agent; any other stop is aborted and thrown.
    public static func update(cwd: String, base: String, rebase: Bool, timeout: TimeInterval? = nil,
                              requiresFetch: Bool = false) throws -> Update {
        try checkName(base, cwd: cwd)
        func checkReady() throws {
            if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is already in progress here.") }
            let dirty = (try? git(["status", "--porcelain", "--untracked-files=no"], cwd: cwd)) ?? ""
            guard dirty.isEmpty else { throw Failure(message: "Commit or revert the uncommitted changes first.") }
        }
        try checkReady()
        let fetched = GitWorktree.fetch(repo: cwd, branch: base)
        if requiresFetch, !fetched, hasOriginRef(cwd: cwd, base: base) {
            throw Failure(message: "Couldn’t fetch origin/\(base), so nothing was changed.")
        }
        // The agent may have started its own rebase or merge during the fetch, which the abort below must never undo.
        try checkReady()
        let ref = hasOriginRef(cwd: cwd, base: base) ? "refs/remotes/origin/\(base)" : "refs/heads/\(base)"
        do {
            try git(rebase ? ["rebase", ref] : ["merge", "--no-edit", ref], cwd: cwd, timeout: timeout ?? writeTimeout)
            return .done
        } catch let failure as Failure where failure.timedOut {
            // Killed part-way, git leaves the rebase or merge behind: that is not a conflict.
            throw failure
        } catch {
            guard let stopped = conflict(cwd: cwd) else { throw error }
            // A signer or hook that fails stops git too, with nothing unmerged: undo it and report git's reason.
            // What is in progress is this Update's own, begun on a clean tree.
            if stopped.files.isEmpty, (try? abort(cwd: cwd, stopped.kind)) != nil { throw error }
            return .conflict(stopped)
        }
    }

    /// `git rebase --abort` or `git merge --abort`: the branch exactly as it was before Update.
    public static func abort(cwd: String, _ kind: Conflict.Kind) throws {
        try git([kind == .rebase ? "rebase" : "merge", "--abort"], cwd: cwd, timeout: writeTimeout)
    }

    /// Switch to `name`; a remote branch ("origin/x") switches to its local copy, made to track it
    /// when there is none. git refuses a branch another worktree has, or changes it would overwrite.
    /// Returns the local branch now checked out.
    @discardableResult
    public static func switchBranch(cwd: String, to name: String) throws -> String {
        if name.hasPrefix("origin/") {
            let local = String(name.dropFirst("origin/".count))
            try checkName(local, cwd: cwd)
            if (try? git(["rev-parse", "--verify", "--quiet", "refs/heads/\(local)"], cwd: cwd)) == nil {
                try git(["switch", "--no-progress", "--create", local, "--track", "refs/remotes/\(name)"], cwd: cwd, timeout: writeTimeout)
                return local
            }
            try git(["switch", "--no-progress", local], cwd: cwd, timeout: writeTimeout)
            return local
        }
        try checkName(name, cwd: cwd)
        try git(["switch", "--no-progress", name], cwd: cwd, timeout: writeTimeout)
        return name
    }

    /// `git switch -c <name>` from HEAD, carrying uncommitted changes along.
    public static func createBranch(cwd: String, name: String) throws {
        if let problem = invalidName(name, cwd: cwd) { throw Failure(message: problem) }
        try git(["switch", "--no-progress", "--create", name.trimmingCharacters(in: .whitespacesAndNewlines)], cwd: cwd, timeout: writeTimeout)
    }

    /// `git branch -m <old> <new>`: the local branch only; a pushed one keeps its remote name.
    public static func renameBranch(cwd: String, from old: String, to new: String) throws {
        try checkName(old, cwd: cwd)
        if let problem = invalidName(new, cwd: cwd) { throw Failure(message: problem) }
        try git(["branch", "--move", old, new.trimmingCharacters(in: .whitespacesAndNewlines)], cwd: cwd)
    }

    /// `git fetch origin`: the picker's Fetch from origin. Remote-tracking refs only.
    public static func fetchAll(cwd: String) throws {
        try git(["fetch", "--quiet", "--no-progress", "origin"], cwd: cwd, timeout: GitWorktree.networkTimeout * 3)
    }

    // MARK: Running

    private static func checkName(_ name: String, cwd: String) throws {
        guard !name.hasPrefix("-"), (try? git(["check-ref-format", "--branch", name], cwd: cwd)) != nil else {
            throw Failure(message: "“\(name)” isn’t a valid branch name.")
        }
    }

    @discardableResult
    public static func git(_ arguments: [String], cwd: String, timeout: TimeInterval = 60) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // A rebase or merge never stops for an editor: merges keep git's message.
        environment["GIT_EDITOR"] = "true"
        // Hooks, filters and signing tools are on the person's PATH, which an app opened from Finder lacks.
        if let path = LoginShell.path { environment["PATH"] = path }
        let result: BoundedCommand.Result
        do {
            result = try BoundedCommand.run(["/usr/bin/git", "-C", (cwd as NSString).expandingTildeInPath] + arguments,
                                            environment: environment, timeout: timeout, outputLimit: 8 << 20)
        } catch {
            var failure = Failure(message: "git stopped: \(error)")
            failure.timedOut = error as? BoundedCommand.Failure == .timedOut
            throw failure
        }
        guard result.status == 0 else {
            let errors = GitOutputText.failure(String(decoding: result.errors, as: UTF8.self))
            let output = GitOutputText.failure(String(decoding: result.output, as: UTF8.self))
            let text = errors.isEmpty ? output : errors
            throw Failure(message: text.isEmpty ? "git \(arguments.first ?? "") failed (exit \(result.status))." : text)
        }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What git says once the card opens: the lines changed since the base, and how far behind it the
/// branch is. `base` nil when no base resolves (no origin, no such branch).
public struct BranchCardGit: Equatable, Sendable {
    public var sync: BranchSyncStatus?
    public var featureBranch: String?
    public var additions = 0
    public var deletions = 0
    public var base: String?
    public var behind = 0
    /// Legacy Push eligibility, including first publish. Never display this as a sync count.
    public var ahead = 0
    /// When this checkout last fetched the branch it is on; nil when its last fetch was of something else.
    public var fetchedAt: Date?

    public init(additions: Int = 0, deletions: Int = 0, base: String? = nil, behind: Int = 0, ahead: Int = 0) {
        self.additions = additions
        self.deletions = deletions
        self.base = base
        self.behind = behind
        self.ahead = ahead
    }
}

/// The card's git reads, in one checkout. Blocking; call off the main thread.
public enum BranchCardGitReader {
    private enum ReadPurpose { case update, status(String?) }

    /// Original base lookup for the Update sheet. Never consult the Changes preference here.
    public static func read(cwd: String, base: String?, executable: String = "/usr/bin/git") -> BranchCardGit {
        read(cwd: cwd, base: base, executable: executable, purpose: .update)
    }

    public static func status(cwd: String, base: String?, changesBase: String?) -> BranchCardGit {
        read(cwd: cwd, base: base, executable: "/usr/bin/git", purpose: .status(changesBase))
    }

    private static func read(cwd: String, base: String?, executable: String, purpose: ReadPurpose) -> BranchCardGit {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // The diffstat runs the repository's filters (Git LFS), from the person's PATH.
        if let path = LoginShell.path { environment["PATH"] = path }
        let directory = (cwd as NSString).expandingTildeInPath
        func git(_ arguments: [String]) -> String? {
            guard let result = try? BoundedCommand.run([executable, "--no-optional-locks", "-C", directory] + arguments,
                                                       environment: environment, timeout: 10, outputLimit: 1 << 20),
                  result.status == 0 else { return nil }
            return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A worktree's recorded base (origin's copy first); else origin's default branch.
        let candidates = base.map { ["origin/\($0)", $0] } ?? [git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])].compactMap { $0 }
        let ref = candidates.first { git(["rev-parse", "--verify", "--quiet", "\($0)^{commit}"]) != nil }
        var status = BranchCardGit()
        if let ref {
            status.base = baseName(ref)
            status.behind = git(["rev-list", "--count", "HEAD..\(ref)"]).flatMap { Int($0) } ?? 0
        }
        status.ahead = (git(["rev-list", "--count", "@{upstream}..HEAD"]) ?? ref.flatMap { git(["rev-list", "--count", "\($0)..HEAD"]) })
            .flatMap { Int($0) } ?? 0
        guard case .status(let preference) = purpose else {
            let from = ref.flatMap { git(["merge-base", $0, "HEAD"]) } ?? "HEAD"
            (status.additions, status.deletions) = shortstat(git(["diff", "--shortstat", from]) ?? "")
            return status
        }

        // Leave the legacy Update base/lag and Push eligibility above untouched.
        status.sync = tracking(git)
        if let branch = status.sync?.branch, let path = git(["rev-parse", "--git-path", "FETCH_HEAD"]) {
            status.fetchedAt = fetchedAt(URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)), branch: branch)
        }
        var from = "HEAD"
        if let branch = status.sync?.branch, let comparison = ChangesService.comparisonBase(preference, git: git),
           branch != comparison.branch {
            status.featureBranch = branch
            from = git(["merge-base", comparison.oid, "HEAD"]) ?? "HEAD"
        }
        // Use the Changes snapshot rules (including size limits and nested repositories)
        // only when git diff would omit untracked files. Never write the user's index.
        var args = ["diff", "--shortstat", from]
        if git(["ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", ":/"]) != "",
           let tree = try? snapshotTree(directory) {
            args.append(tree)
        }
        (status.additions, status.deletions) = shortstat(git(args) ?? "")
        return status
    }

    private static func snapshotTree(_ directory: String) throws -> String {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let changes = ChangesService(directory: temp)
        return try changes.snapshot(changes.repository(directory)).tree
    }

    /// FETCH_HEAD's date, if that fetch read `branch`.
    private static func fetchedAt(_ url: URL, branch: String) -> Date? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.contains("branch '\(branch)' of ") else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func tracking(_ git: ([String]) -> String?) -> BranchSyncStatus? {
        guard let ref = git(["symbolic-ref", "-q", "HEAD"]), ref.hasPrefix("refs/heads/") else { return nil }
        let branch = String(ref.dropFirst("refs/heads/".count))
        guard let upstream = git(["for-each-ref", "--format=%(upstream)", ref]), !upstream.isEmpty else {
            return BranchSyncStatus(branch: branch, upstream: nil)
        }
        guard let tip = git(["show-ref", "--verify", "--hash", upstream]), ChangesService.isOID(tip),
              let counts = git(["rev-list", "--left-right", "--count", "HEAD...\(tip)"])?.split(whereSeparator: \.isWhitespace),
              counts.count == 2, let ahead = Int(counts[0]), let behind = Int(counts[1]) else {
            return BranchSyncStatus(branch: branch, upstream: upstream)
        }
        return BranchSyncStatus(branch: branch, upstream: upstream, ahead: ahead, behind: behind)
    }

    /// "origin/main" reads as "main".
    public static func baseName(_ ref: String) -> String { ref.hasPrefix("origin/") ? String(ref.dropFirst("origin/".count)) : ref }

    /// `git diff --shortstat`: " 3 files changed, 71 insertions(+), 8 deletions(-)".
    public static func shortstat(_ text: String) -> (additions: Int, deletions: Int) {
        var additions = 0, deletions = 0
        for part in text.split(separator: ",") {
            let words = part.split(separator: " ")
            guard let count = words.first.flatMap({ Int($0) }), let kind = words.dropFirst().first else { continue }
            if kind.hasPrefix("insertion") { additions = count } else if kind.hasPrefix("deletion") { deletions = count }
        }
        return (additions, deletions)
    }
}
