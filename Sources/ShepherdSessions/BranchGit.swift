import Foundation
import CryptoKit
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
    public static func push(cwd: String, branch: String, expected: BranchSyncStatus? = nil) throws {
        try checkName(branch, cwd: cwd)
        guard let status = tracking(cwd), status.branch == branch, expected == nil || status == expected,
              conflict(cwd: cwd) == nil else {
            throw Failure(message: "Checkout changed or integration in progress. Refresh first.")
        }
        let configured = status.upstream != nil
        guard status.canPublish || (configured && status.readOnlyReason == nil && status.writeIdentity != nil) else {
            throw Failure(message: status.readOnlyReason ?? "Check the origin push destination and tracking in Git.")
        }
        // No tracking configuration is not proof the remote branch is new. Never adopt
        // an existing branch, even when a push would be a fast-forward.
        if !configured {
            guard try git(["ls-remote", "--heads", "origin", "refs/heads/\(branch)"], cwd: cwd, timeout: 30).isEmpty else {
                throw Failure(message: "This branch exists on origin. Fetch and configure tracking first.")
            }
        }
        guard tracking(cwd) == status, conflict(cwd: cwd) == nil else {
            throw Failure(message: "Checkout or origin changed. Refresh first.")
        }
        do {
            try git(["push", "--no-progress", "--no-follow-tags", "--recurse-submodules=no"] + (configured ? [] : ["--set-upstream"]) + ["origin", "refs/heads/\(branch):refs/heads/\(branch)"], cwd: cwd, timeout: 120)
        } catch {
            guard rewrittenAfterPush(cwd: cwd, branch: branch) else { throw error }
            throw Failure(message: "\(branch) was amended after it was pushed; push with --force-with-lease in a terminal if you mean to replace it.")
        }
    }

    /// The upstream is gone and must stay the same missing one while a fix runs.
    private static func checkGone(_ cwd: String, _ expected: BranchSyncStatus) throws {
        try checkName(expected.branch, cwd: cwd)
        guard expected.upstream != nil, expected.tip == nil, tracking(cwd) == expected, conflict(cwd: cwd) == nil else {
            throw Failure(message: "Tracking or checkout changed. Refresh first.")
        }
    }

    /// Creates origin's deleted copy of this branch again. origin is asked first: a copy that is still there is
    /// someone's work this checkout hasn't fetched, so it is never pushed over.
    public static func publishAgain(cwd: String, expected: BranchSyncStatus) throws {
        try checkGone(cwd, expected)
        let branch = expected.branch
        guard expected.upstream == "refs/remotes/origin/\(branch)",
              try git(["config", "--get-all", "branch.\(branch).remote"], cwd: cwd) == "origin",
              try git(["config", "--get-all", "branch.\(branch).merge"], cwd: cwd) == "refs/heads/\(branch)" else {
            throw Failure(message: "\(branch) tracks another branch. Use Git to choose where it goes.")
        }
        guard expected.writeIdentity != nil, BranchCardGitReader.pushesToOrigin(branch: branch, git: { try? git($0, cwd: cwd) }) else {
            throw Failure(message: "Check the origin fetch and push configuration in Git.")
        }
        guard try git(["ls-remote", "origin", "refs/heads/\(branch)"], cwd: cwd, timeout: GitWorktree.networkTimeout * 3).isEmpty else {
            throw Failure(message: "origin still has \(branch). Fetch from origin instead.")
        }
        try checkGone(cwd, expected)
        try git(["push", "--no-progress", "--no-follow-tags", "--recurse-submodules=no", "origin", "refs/heads/\(branch):refs/heads/\(branch)"],
                cwd: cwd, timeout: 120)
    }

    /// Points a branch whose upstream is gone at another of origin's branches. Only its tracking configuration changes.
    public static func track(cwd: String, expected: BranchSyncStatus, upstream: String) throws {
        try checkGone(cwd, expected)
        let name = upstream.hasPrefix("origin/") ? String(upstream.dropFirst("origin/".count)) : ""
        guard !name.isEmpty else { throw Failure(message: "Choose one of origin’s branches.") }
        try checkName(name, cwd: cwd)
        guard hasOriginRef(cwd: cwd, base: name) else { throw Failure(message: "origin/\(name) isn’t here. Fetch it first.") }
        try git(["branch", "--set-upstream-to=refs/remotes/origin/\(name)", expected.branch], cwd: cwd)
    }

    /// Commit & push deliberately advances HEAD, not the approved destination or upstream.
    public static func pushCommitted(cwd: String, commit: String, expected: BranchSyncStatus) throws {
        guard let current = tracking(cwd), current.branch == expected.branch,
              current.head.hasPrefix(commit), !commit.isEmpty,
              current.writeIdentity == expected.writeIdentity, current.upstream == expected.upstream,
              current.tip == expected.tip, current.canPush, current.canPublish == expected.canPublish else {
            throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
        }
        try push(cwd: cwd, branch: expected.branch, expected: current)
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

    /// A required fetch never falls through to a local or cached ref. A local-only
    /// caller can explicitly integrate its local base without promising a fetch.
    public static func update(cwd: String, base: String, rebase: Bool, timeout: TimeInterval? = nil,
                              requiresFetch: Bool = false, expectedBranch: String? = nil, expectedHead: String? = nil,
                              confirmation: BranchCardGit? = nil) throws -> Update {
        try checkName(base, cwd: cwd)
        let expected = try ready(cwd)
        guard expectedBranch == nil || expectedBranch == expected.branch,
              expectedHead == nil || expectedHead == expected.head else {
            throw Failure(message: "Checkout changed. Refresh before updating.")
        }
        guard expected.branch != base else { throw Failure(message: "Already on the base branch.") }
        guard let before = tracking(cwd), before.writeIdentity != nil,
              before.branch == expected.branch, before.head == expected.head else {
            throw Failure(message: "Cannot verify this checkout. Refresh first.")
        }
        let remoteRef = "refs/remotes/origin/\(base)"
        let localRef = "refs/heads/\(base)"
        let origin = try git(["remote"], cwd: cwd).split(separator: "\n").contains("origin")
        let ref = hasOriginRef(cwd: cwd, base: base) ? remoteRef : localRef
        if let confirmation {
            guard confirmation.sync == before, confirmation.base == base, confirmation.baseRef == ref,
                  let tip = confirmation.baseTip, try git(["rev-parse", "--verify", ref], cwd: cwd) == tip else {
                throw Failure(message: "Branch or base changed. Refresh first.")
            }
        }
        let fetched = origin && GitWorktree.fetch(repo: cwd, branch: base)
        if requiresFetch && !fetched {
            throw Failure(message: "Couldn’t fetch origin/\(base), so nothing was changed.")
        }
        let targetRef = fetched ? remoteRef : ref
        let target = try git(["rev-parse", "--verify", "\(targetRef)^{commit}"], cwd: cwd)
        if fetched, try git(["rev-parse", "--verify", "FETCH_HEAD"], cwd: cwd) != target {
            throw Failure(message: "Fetched base does not match the tracking ref. Check the origin fetch configuration.")
        }
        // A concurrent operation during fetch belongs to its caller; never auto-abort it.
        guard try ready(cwd) == expected, tracking(cwd) == before,
              confirmation == nil || (confirmation?.baseTip == target && confirmation?.baseRef == targetRef) else {
            throw Failure(message: "Checkout or base changed during fetch. Refresh first.")
        }
        return try integrate(cwd, target: target, method: rebase ? .rebase : .merge, timeout: timeout)
    }

    /// Uncommitted files, new ones too: what a sync or an update refuses over.
    public static func isDirty(cwd: String) -> Bool {
        (try? git(["status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"], cwd: cwd))?.isEmpty != true
    }

    /// The commit sheet captures the same identity as the branch card before any hooks run.
    public static func tracking(_ cwd: String) -> BranchSyncStatus? {
        BranchCardGitReader.syncStatus { try? git($0, cwd: cwd) }
    }

    private static func ready(_ cwd: String) throws -> (branch: String, head: String) {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is already in progress here.") }
        guard try git(["status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"], cwd: cwd).isEmpty else {
            throw Failure(message: "Commit or revert the uncommitted changes first.")
        }
        let branch = try git(["branch", "--show-current"], cwd: cwd)
        guard !branch.isEmpty else { throw Failure(message: "Switch to a branch first.") }
        return (branch, try git(["rev-parse", "--verify", "HEAD"], cwd: cwd))
    }

    public enum SyncMethod: Sendable { case pull, merge, rebase }

    /// Local user action only. No client-supplied remote, ref or comparison enters a command.
    public static func sync(cwd: String, expected: BranchSyncStatus, method: SyncMethod) throws -> Update {
        if let reason = expected.readOnlyReason { throw Failure(message: reason) }
        try checkName(expected.branch, cwd: cwd)
        guard try ready(cwd) == (expected.branch, expected.head), tracking(cwd) == expected else {
            throw Failure(message: "Tracking or checkout changed. Refresh first.")
        }
        guard GitWorktree.fetch(repo: cwd, branch: expected.branch),
              let current = tracking(cwd), current.readOnlyReason == nil, current.upstream == expected.upstream,
              current.writeIdentity == expected.writeIdentity,
              let tip = current.tip, try git(["rev-parse", "--verify", "FETCH_HEAD"], cwd: cwd) == tip,
              try ready(cwd) == (expected.branch, expected.head) else {
            throw Failure(message: "Fetch failed or checkout changed. Refresh and check tracking.")
        }
        guard method == .pull || current == expected else {
            throw Failure(message: "Upstream changed. Review the new commits first.")
        }
        return try integrate(cwd, target: tip, method: method, timeout: nil)
    }

    private static func integrate(_ cwd: String, target: String, method: SyncMethod, timeout: TimeInterval?) throws -> Update {
        let arguments: [String]
        switch method {
        case .pull: arguments = ["merge", "--ff-only", "--no-autostash", target]
        case .merge: arguments = ["merge", "--no-edit", "--no-autostash", target]
        case .rebase: arguments = ["rebase", "--no-autostash", "--no-update-refs", target]
        }
        do {
            try git(arguments, cwd: cwd, timeout: timeout ?? writeTimeout)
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
        guard ChangesService.isSafeName(name), (try? git(["check-ref-format", "--branch", name], cwd: cwd)) == name else {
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
    public var canPublish: Bool { sync?.canPublish == true }
    public var canPush: Bool { sync?.canPush == true }
    public var additions = 0
    public var deletions = 0
    public var base: String?
    public var baseRef: String?
    public var baseTip: String?
    public var behind = 0
    /// Legacy display value. Use sync.ahead to distinguish no upstream from zero.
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
    public static func read(cwd: String, base: String?, executable: String = "/usr/bin/git") -> BranchCardGit {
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
        let ref = comparisonBase(base, git: git)
        var status = BranchCardGit()
        status.sync = syncStatus(git: git)
        if let branch = status.sync?.branch, let path = git(["rev-parse", "--git-path", "FETCH_HEAD"]) {
            status.fetchedAt = fetchedAt(URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)), branch: branch)
        }
        status.ahead = status.sync?.ahead ?? 0
        status.base = ref.map(baseName)
        status.baseRef = ref.map(qualifiedBase)
        status.baseTip = status.baseRef.flatMap { git(["rev-parse", "--verify", $0]) }
        let comparison = status.base == status.sync?.branch ? nil : status.baseTip
        if let comparison {
            status.behind = git(["rev-list", "--count", "HEAD..\(comparison)"]).flatMap { Int($0) } ?? 0
        }
        let from = comparison.flatMap { git(["merge-base", $0, "HEAD"]) } ?? "HEAD"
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

    /// FETCH_HEAD's date, if that fetch read `branch`.
    private static func fetchedAt(_ url: URL, branch: String) -> Date? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.contains("branch '\(branch)' of ") else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func snapshotTree(_ directory: String) throws -> String {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let changes = ChangesService(directory: temp)
        return try changes.snapshot(changes.repository(directory)).tree
    }

    static func qualifiedBase(_ name: String) -> String {
        name.hasPrefix("origin/") ? "refs/remotes/\(name)" : "refs/heads/\(name)"
    }

    /// Resolve only branches, not a tag with the same name. Missing preferences never
    /// silently switch the comparison to a different release line.
    static func comparisonBase(_ preference: String?, git: ([String]) -> String?) -> String? {
        var candidates: [String]
        if let preference {
            guard ChangesService.isSafeName(preference) else { return nil }
            candidates = preference.hasPrefix("origin/") ? [preference] : ["origin/\(preference)", preference]
        } else {
            let prefix = "refs/remotes/origin/"
            let symbolic = git(["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])
            candidates = symbolic.flatMap { $0.hasPrefix(prefix) ? ["origin/" + String($0.dropFirst(prefix.count))] : nil } ?? []
            candidates += ["origin/main", "origin/master", "main", "master"]
        }
        return candidates.first { candidate in
            let ref = qualifiedBase(candidate)
            return ChangesService.isSafeName(candidate) && git(["check-ref-format", ref]) != nil
                && git(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"]) != nil
        }
    }

    /// origin is one place, read from and pushed to alike, with nothing sending `branch` elsewhere.
    static func pushesToOrigin(branch: String, git: ([String]) -> String?) -> Bool {
        writeDestination(git: git, branch: branch).safeOrigin
    }

    private static let salt = UUID().uuidString

    /// Bind confirmations to a worktree and its actual origin, not just ref names and OIDs
    /// shared by multiple clones. Only the opaque token leaves this process.
    private static func writeDestination(git: ([String]) -> String?, branch: String)
        -> (identity: String?, safeOrigin: Bool, publishable: Bool) {
        guard let directory = git(["rev-parse", "--absolute-git-dir"]),
              let names = git(["config", "--name-only", "--list"]) else { return (nil, false, false) }
        let keys = Set(names.split(separator: "\n").map(String.init))
        let remoteKey = "branch.\(branch).remote", mergeKey = "branch.\(branch).merge"
        var parts = [salt, directory, branch]
        var allowed = !keys.contains("remote.origin.mirror")
        for key in [remoteKey, mergeKey, "branch.\(branch).pushremote", "remote.pushdefault", "remote.origin.fetch"] where keys.contains(key) {
            guard let value = git(["config", "--get-all", key]) else { return (nil, false, false) }
            parts += [key, value]
            if (key.hasSuffix(".pushremote") || key == "remote.pushdefault"), value != "origin" { allowed = false }
            if key == "remote.origin.fetch", value != "+refs/heads/*:refs/remotes/origin/*" { allowed = false }
        }
        let fetch = git(["remote", "get-url", "--all", "origin"])
        let push = git(["remote", "get-url", "--push", "--all", "origin"])
        parts += [fetch ?? "", push ?? ""]
        let identity = Data(SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))).base64EncodedString()
        guard allowed, let fetch, !fetch.isEmpty, !fetch.contains("\n"), fetch == push,
              keys.contains("remote.origin.fetch") else { return (identity, false, false) }
        let unconfigured = !keys.contains(remoteKey) && !keys.contains(mergeKey)
        let fresh = unconfigured && git(["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/origin/\(branch)"]) == ""
        return (identity, true, fresh)
    }

    static func syncStatus(git: ([String]) -> String?) -> BranchSyncStatus? {
        guard let ref = git(["symbolic-ref", "-q", "HEAD"]), ref.hasPrefix("refs/heads/"),
              let head = git(["rev-parse", "--verify", ref]) else { return nil }
        let branch = String(ref.dropFirst("refs/heads/".count))
        let tracking = git(["for-each-ref", "--count=1", "--format=%(upstream)", ref])
        let upstream = tracking.flatMap { $0.isEmpty ? nil : $0 }
        let tip = upstream.flatMap { git(["rev-parse", "--verify", "--quiet", $0]) }
        let counts = tip.flatMap { git(["rev-list", "--left-right", "--count", "\(head)...\($0)"]) }?
            .split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        let destination = writeDestination(git: git, branch: branch)
        let publishable = tracking == "" && destination.publishable
        let reason: String?
        if !destination.safeOrigin {
            reason = "Check the origin fetch and push configuration in Git."
        } else if upstream == nil {
            reason = publishable ? "Not published. Publish to origin first." : "Fetch origin and repair tracking in Git."
        } else if upstream != "refs/remotes/origin/\(branch)" ||
                    git(["config", "--get-all", "branch.\(branch).remote"]) != "origin" ||
                    git(["config", "--get-all", "branch.\(branch).merge"]) != ref {
            reason = "Only a same-name origin upstream can sync here. Use Git for other tracking configurations."
        } else if counts?.count != 2 {
            reason = "Fetch origin or repair the missing upstream."
        } else {
            reason = nil
        }
        return BranchSyncStatus(branch: branch, head: head, upstream: upstream, tip: tip,
                                ahead: counts?.count == 2 ? counts?[0] : nil,
                                behind: counts?.count == 2 ? counts?[1] : nil, readOnlyReason: reason,
                                writeIdentity: destination.identity, publishable: publishable)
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
