import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// The branch card's git changes on real repositories (docs/rules.md "Only these paths mutate
/// repositories"): each does what it says, refuses what it must, and Abort restores a stopped
/// update exactly.
@Suite("Branch git")
struct BranchGitTests {
    @Test func requiredFetchCannotIntegrateAChangedLocalNamesake() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try git(["switch", "-qc", "local-base"], in: repo.clone)
        try repo.commit("only-local", "unexpected", in: repo.clone)
        try git(["switch", "-q", "agent/refund-events"], in: repo.clone)
        let before = try repo.head()
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: repo.clone.path, base: "local-base", rebase: false, requiresFetch: true)
        }
        #expect(try repo.head() == before)
    }

    @Test func firstPublishRequiresAnUnconfiguredAndAbsentDestination() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        func read() -> BranchCardGit { BranchCardGitReader.read(cwd: cwd, base: nil) }
        let first = read()
        #expect(first.canPublish && first.canPush && first.sync?.ahead == nil)
        try git(["branch", branch], in: repo.origin)
        try repo.commit("new", "ours", in: repo.clone)
        let before = try git(["rev-parse", branch], in: repo.origin)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: read().sync) }
        #expect(try git(["rev-parse", branch], in: repo.origin) == before)
        try git(["fetch", "-q"], in: repo.clone)
        #expect(!read().canPublish && !read().canPush)
        try git(["branch", "--set-upstream-to=origin/\(branch)"], in: repo.clone)
        #expect(!read().canPublish && read().canPush)
        try git(["update-ref", "-d", "refs/remotes/origin/\(branch)"], in: repo.clone)
        #expect(!read().canPublish && !read().canPush)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
    }

    @Test func commitAndPushRejectsChangedDestinationEvenAfterSuccessfulCommit() throws {
        let repo = try Clone(), replacement = try Clone()
        defer { repo.remove(); replacement.remove() }
        let cwd = repo.clone.path
        let before = try #require(BranchGit.tracking(cwd))
        try repo.commit("file", "committed", in: repo.clone)
        let commit = try repo.head()
        try git(["remote", "set-url", "--push", "origin", replacement.origin.path], in: repo.clone)
        #expect(BranchGit.tracking(cwd)?.canPublish == false)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.pushCommitted(cwd: cwd, commit: commit, expected: before)
        }
        #expect(try git(["branch", "--list", before.branch], in: replacement.origin).isEmpty)
        #expect(try repo.head() == commit)
    }

    @Test func changedTrackingOrOriginInvalidatesConfirmation() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try git(["branch", branch], in: repo.origin)
        try git(["fetch", "-q"], in: repo.clone)
        try git(["branch", "--set-upstream-to=origin/\(branch)"], in: repo.clone)
        let card = BranchCardGitReader.read(cwd: cwd, base: "main")
        let expected = try #require(card.sync)
        #expect(expected.behind == 0 && expected.ahead == 0 && !card.canPush)
        try git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: expected) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: cwd, base: "main", rebase: true, confirmation: card)
        }
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty)
        try git(["remote", "set-url", "origin", repo.origin.path], in: repo.clone)
        try git(["branch", "--set-upstream-to=origin/main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        try git(["switch", "-q", "main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: expected) }
    }

    @Test(arguments: [BranchGit.SyncMethod.merge, .rebase])
    func pullOnlyFastForwardsAndDivergenceNeedsExplicitIntegration(method: BranchGit.SyncMethod) throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branch = try repo.branch()
        func read() -> BranchCardGit { BranchCardGitReader.read(cwd: cwd, base: "main") }
        #expect(read().sync?.ahead == nil)
        try BranchGit.push(cwd: cwd, branch: branch)
        let initial = try #require(read().sync)
        try git(["switch", "-q", branch], in: repo.origin)
        try repo.commit("remote", "first\n", in: repo.origin)
        try "dirty".write(to: repo.clone.appendingPathComponent("scratch"), atomically: true, encoding: .utf8)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: initial, method: .pull) }
        try FileManager.default.removeItem(at: repo.clone.appendingPathComponent("scratch"))
        #expect(try BranchGit.sync(cwd: cwd, expected: initial, method: .pull) == .done)
        #expect(try repo.head() == repo.head("@{u}"))
        try repo.commit("local", "ours\n", in: repo.clone)
        try repo.commit("remote", "second\n", in: repo.origin)
        let stale = try #require(read().sync)
        let original = try repo.head()
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: stale, method: .pull) }
        #expect(try repo.head() == original)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: stale, method: method) }
        let card = read()
        let latest = try #require(card.sync)
        #expect(card.behind == 0 && latest.behind == 1 && latest.ahead == 1)
        #expect(try BranchGit.sync(cwd: cwd, expected: latest, method: method) == .done)
        #expect(read().sync?.behind == 0)
    }

    @Test func trackingAnotherBranchOrMissingTipDoesNotPublish() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branch = try repo.branch()
        try git(["branch", "--set-upstream-to=origin/main"], in: repo.clone)
        let other = try #require(BranchCardGitReader.read(cwd: cwd, base: nil).sync)
        #expect(other.ahead == 0 && other.readOnlyReason != nil)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: other, method: .pull) }
        try git(["config", "branch.\(branch).merge", "refs/heads/\(branch)"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
        #expect(try git(["branch", "--list", branch], in: repo.origin).isEmpty)
    }

    /// An upstream deleted on origin can be created again, never over a copy origin still has.
    @Test func publishingAgainAsksOriginFirst() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branch = try repo.branch()
        try BranchGit.push(cwd: cwd, branch: branch)
        try git(["update-ref", "-d", "refs/remotes/origin/\(branch)"], in: repo.clone)
        let gone = try #require(BranchCardGitReader.read(cwd: cwd, base: "main").sync)
        #expect(gone.tip == nil && gone.upstream != nil)
        let theirs = try git(["rev-parse", branch], in: repo.origin)
        try repo.commit("local", "ours\n", in: repo.clone)
        let moved = try #require(BranchCardGitReader.read(cwd: cwd, base: "main").sync)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.publishAgain(cwd: cwd, expected: gone) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.publishAgain(cwd: cwd, expected: moved) }
        #expect(try git(["rev-parse", branch], in: repo.origin) == theirs)

        try git(["branch", "-D", branch], in: repo.origin)
        try BranchGit.publishAgain(cwd: cwd, expected: moved)
        let read = BranchCardGitReader.read(cwd: cwd, base: "main")
        #expect(read.sync?.ahead == 0 && read.sync?.readOnlyReason == nil)
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == repo.head())
        #expect(throws: BranchGit.Failure.self) { try BranchGit.publishAgain(cwd: cwd, expected: moved) }
    }

    @Test func trackingAnotherBranchChangesConfigurationOnly() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branch = try repo.branch()
        try BranchGit.push(cwd: cwd, branch: branch)
        let healthy = try #require(BranchCardGitReader.read(cwd: cwd, base: "main").sync)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.track(cwd: cwd, expected: healthy, upstream: "origin/main") }
        try git(["update-ref", "-d", "refs/remotes/origin/\(branch)"], in: repo.clone)
        let gone = try #require(BranchCardGitReader.read(cwd: cwd, base: "main").sync)
        let head = try repo.head()
        for bad in ["main", "origin/absent", "origin/--force", "origin/"] {
            #expect(throws: BranchGit.Failure.self) { try BranchGit.track(cwd: cwd, expected: gone, upstream: bad) }
        }
        try BranchGit.track(cwd: cwd, expected: gone, upstream: "origin/main")
        let read = try #require(BranchCardGitReader.read(cwd: cwd, base: "main").sync)
        #expect(read.upstream == "refs/remotes/origin/main" && read.readOnlyReason != nil)
        #expect(try repo.head() == head)
    }

    /// "Fetched 2m ago" is about the branch's own upstream: a fetch of the base alone says nothing of it.
    @Test func theFetchAgeIsTheBranchsOwn() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: cwd, branch: repo.branch())
        try git(["fetch", "-q", "origin", "main"], in: repo.clone)
        #expect(BranchCardGitReader.read(cwd: cwd, base: "main").fetchedAt == nil)
        try git(["fetch", "-q", "origin"], in: repo.clone)
        #expect(BranchCardGitReader.read(cwd: cwd, base: "main").fetchedAt != nil)
    }

    /// An origin and a clone on `agent/refund-events`, with `ledger.go` the branch can conflict on.
    struct Clone {
        let origin: URL
        let clone: URL

        init() throws {
            origin = try makeScratchRepo(files: ["ledger.go": "a\nb\n"])
            clone = try makeScratchDirectory("clone")
            try git(["clone", "-q", origin.path, clone.path], in: clone.deletingLastPathComponent())
            for args in [["config", "user.name", "T"], ["config", "user.email", "t@example.com"], ["switch", "-qc", "agent/refund-events"]] {
                try git(args, in: clone)
            }
        }

        func commit(_ file: String, _ text: String, in dir: URL, _ message: String = "change") throws {
            try text.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try git(["add", "."], in: dir)
            try git(["commit", "-qm", message], in: dir)
        }

        func head(_ ref: String = "HEAD") throws -> String { try git(["rev-parse", ref], in: clone).trimmingCharacters(in: .whitespacesAndNewlines) }
        func branch() throws -> String { try git(["branch", "--show-current"], in: clone).trimmingCharacters(in: .whitespacesAndNewlines) }
        func remove() { for url in [origin, clone] { try? FileManager.default.removeItem(at: url) } }

        func hook(_ name: String, _ script: String) throws {
            try Self.script(clone.appendingPathComponent(".git/hooks/\(name)"), script)
        }

        static func script(_ url: URL, _ body: String) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// A hook's tool is on the person's PATH, which an app opened from Finder doesn't have.
    @Test func commitAndNewWorktreeFindAHooksToolOnTheLoginPath() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let tools = try makeScratchDirectory("tools")
        defer { try? FileManager.default.removeItem(at: tools) }
        try Clone.script(tools.appendingPathComponent("refund-lint"), "exit 0")
        try repo.hook("pre-commit", "refund-lint")
        try repo.hook("post-checkout", "refund-lint")
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        let path = tools.path + ":/usr/bin:/bin"

        let id = try LoginShell.$suppliedPath.withValue(path) {
            try BranchGit.commit(cwd: repo.clone.path, paths: ["ledger.go"], message: "Emit refunds", amend: false)
        }
        #expect(try repo.head().hasPrefix(id))

        let worktree = try LoginShell.$suppliedPath.withValue(path) {
            try GitWorktree.add(repo: repo.clone.path, branch: "agent/hooked")
        }
        defer { try? git(["worktree", "remove", "--force", worktree], in: repo.clone) }
        #expect(FileManager.default.fileExists(atPath: worktree + "/ledger.go"))
    }

    @Test func commitAndUpdateStopAtTheWriteTimeoutAndSayThat() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("notes.txt", "n\n", in: repo.clone)
        try repo.commit("main.txt", "1\n", in: repo.origin)

        // The hooks outlast the shortened limit, so git is always killed inside them.
        try repo.hook("pre-commit", "sleep 30")
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.$writeTimeout.withValue(1) {
                try BranchGit.commit(cwd: repo.clone.path, paths: ["ledger.go"], message: "x", amend: false)
            }
        }
        try git(["checkout", "-q", "--", "ledger.go"], in: repo.clone)

        // The rebase is already under way when its checkout hook runs.
        try repo.hook("post-checkout", "sleep 30")
        #expect(throws: BranchGit.Failure.self, "a timeout is not a conflict") {
            try BranchGit.$writeTimeout.withValue(3) {
                try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true)
            }
        }
    }

    @Test func pushSendsTheBranchAndSetsItsUpstream() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nB\n", in: repo.clone)
        try repo.commit("ledger.go", "a\nB\nc\n", in: repo.clone)
        #expect(throws: (any Error).self, "no upstream before the first push") { try git(["rev-parse", "@{upstream}"], in: repo.clone) }
        let publish = try #require(BranchGit.tracking(repo.clone.path))
        #expect(publish.canPublish)
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events", expected: publish)
        #expect(BranchGit.tracking(repo.clone.path)?.canPush == false)
        #expect(try git(["rev-parse", "agent/refund-events"], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: repo.clone.path, branch: "--force") }
    }

    @Test func commitTakesOnlyTheTickedFiles() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        try "new\n".write(to: repo.clone.appendingPathComponent("refund.go"), atomically: true, encoding: .utf8)
        try "scratch\n".write(to: repo.clone.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let id = try BranchGit.commit(cwd: repo.clone.path, paths: ["ledger.go", "refund.go"], message: "Emit refunds\n\nWith a codec.", amend: false)
        #expect(try repo.head().hasPrefix(id))
        #expect(try git(["show", "--name-only", "--format=%B", "HEAD"], in: repo.clone) == "Emit refunds\n\nWith a codec.\n\n\nledger.go\nrefund.go\n")
        #expect(try git(["status", "--porcelain"], in: repo.clone) == "?? notes.md\n", "the unticked file stays untracked")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.commit(cwd: repo.clone.path, paths: [], message: "x", amend: false) }
    }

    @Test func amendReplacesAnUnpushedCommit() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        try repo.commit("ledger.go", "a\nB\n", in: repo.clone, "Emit refunds")
        let parent = try repo.head("HEAD~1")
        #expect(BranchGit.amendBlocked(cwd: repo.clone.path) == nil)
        try "new\n".write(to: repo.clone.appendingPathComponent("refund.go"), atomically: true, encoding: .utf8)
        try BranchGit.commit(cwd: repo.clone.path, paths: ["refund.go"], message: "Emit refund events", amend: true)
        #expect(try repo.head("HEAD~1") == parent, "one commit, replaced")
        #expect(try git(["show", "--name-only", "--format=%s", "HEAD"], in: repo.clone) == "Emit refund events\n\nledger.go\nrefund.go\n")
        // No files: only the message changes. Then the amended commit pushes without force.
        try BranchGit.commit(cwd: repo.clone.path, paths: [], message: "Emit refund events from the outbox", amend: true)
        #expect(try repo.head("HEAD~1") == parent)
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        #expect(try git(["rev-parse", "agent/refund-events"], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
    }

    /// Amending a pushed commit is the person's call; Commit & push goes off, and the card's Push
    /// afterwards is refused (never forced) with what happened and how to replace it by hand.
    @MainActor
    @Test func amendingAPushedCommitTurnsPushOff() async throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nB\n", in: repo.clone)
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let pushed = try repo.head()
        #expect(BranchGit.amendBlocked(cwd: repo.clone.path) == nil)
        #expect(BranchGit.pushedTo(cwd: repo.clone.path) == "origin/agent/refund-events")

        let info = try await ReviewCommitGit.info(cwd: repo.clone.path, agentWorking: false, draftsMessage: false) { await LoginShell.run($0, cwd: $1) }
        let form = BranchCommitSheet.Form(info: info, selected: [], title: "Emit refund events", details: "",
                                          amendBlocked: nil, pushedTo: BranchGit.pushedTo(cwd: repo.clone.path))
        #expect(BranchCommitSheet.pushProblem(form, amend: false) == nil)
        #expect(BranchCommitSheet.pushProblem(form, amend: true)
            == "Commit & push is off: the amended commit will differ from origin/agent/refund-events.")

        try BranchGit.commit(cwd: repo.clone.path, paths: [], message: "Emit refund events", amend: true)
        #expect(try repo.head() != pushed && repo.head("HEAD~1") == repo.head("\(pushed)~1"))
        #expect(throws: BranchGit.Failure(message: "agent/refund-events was amended after it was pushed; push with --force-with-lease in a terminal if you mean to replace it.")) {
            try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        }
        #expect(try git(["rev-parse", "agent/refund-events"], in: repo.origin).hasPrefix(pushed), "never forced")
    }

    @Test func amendRefusesDuringAMerge() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nours\n", in: repo.clone)
        try repo.commit("ledger.go", "a\ntheirs\n", in: repo.origin)
        _ = try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: false)
        let before = try repo.head()
        #expect(BranchGit.amendBlocked(cwd: repo.clone.path) == "A rebase or merge is in progress.")
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.commit(cwd: repo.clone.path, paths: [], message: "x", amend: true)
        }
        #expect(try repo.head() == before)
    }

    @Test func aRejectedPushIsNeverForced() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        // Someone else moves the remote branch; ours diverges.
        try git(["switch", "-q", "agent/refund-events"], in: repo.origin)
        try repo.commit("other.txt", "theirs\n", in: repo.origin)
        try git(["switch", "-q", "main"], in: repo.origin)
        let theirs = try git(["rev-parse", "agent/refund-events"], in: repo.origin)
        try repo.commit("ledger.go", "ours\n", in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events") }
        #expect(!BranchGit.rewrittenAfterPush(cwd: repo.clone.path, branch: "agent/refund-events"), "someone else's push isn't an amend")
        #expect(try git(["rev-parse", "agent/refund-events"], in: repo.origin) == theirs)
    }

    @Test func updateRebasesOntoTheFetchedBase() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nB\n", in: repo.clone)
        try repo.commit("main.txt", "1\n", in: repo.origin)
        #expect(try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true) == .done)
        #expect(try git(["merge-base", "--is-ancestor", "origin/main", "HEAD"], in: repo.clone).isEmpty)
        #expect(try repo.head("HEAD~1") == repo.head("origin/main"), "the branch's commit replays on top")
    }

    /// Offline: the Mac's sheet says so and updates onto the cached ref; a device, whose dialog promised a fetch, changes nothing.
    @Test func aFailedFetchStopsOnlyAnUpdateThatRequiresOne() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("main.txt", "1\n", in: repo.origin)
        try git(["fetch", "-q"], in: repo.clone)
        try repo.commit("ledger.go", "a\nB\n", in: repo.clone)
        try git(["remote", "set-url", "origin", repo.clone.path + "-missing"], in: repo.clone)
        let head = try repo.head()

        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true, requiresFetch: true)
        }
        #expect(try repo.head() == head)
        #expect(BranchGit.conflict(cwd: repo.clone.path) == nil)

        #expect(try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true) == .done)
        #expect(try repo.head("HEAD~1") == repo.head("origin/main"))

        // Local-only is an explicit choice, never a fallback from a required fetch.
        try git(["branch", "local-base", "origin/main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: repo.clone.path, base: "local-base", rebase: true, requiresFetch: true)
        }
        #expect(try BranchGit.update(cwd: repo.clone.path, base: "local-base", rebase: true, requiresFetch: false) == .done)
    }

    @Test(arguments: [
        (true as Bool?, "agent/x is up to date. Fetched just now."),
        (false as Bool?, "agent/x is up to date · cached — fetch failed"),
        (nil as Bool?, "agent/x is up to date."),
    ])
    func theSheetSaysWhetherItFetched(fetched: Bool?, message: String) {
        #expect(BranchUpdateSheet.readyMessage(branch: "agent/x", behind: 0, fetched: fetched) == message)
    }

    @Test func aRebaseConflictStopsAndAbortRestoresTheBranch() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nours\n", in: repo.clone)
        try repo.commit("notes.txt", "n\n", in: repo.clone)
        try repo.commit("ledger.go", "a\ntheirs\n", in: repo.origin)
        let before = try repo.head()

        let result = try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true)
        #expect(result == .conflict(BranchGit.Conflict(kind: .rebase, step: 1, steps: 2, files: ["ledger.go"])))
        #expect(BranchGit.conflict(cwd: repo.clone.path)?.files == ["ledger.go"])
        #expect(throws: BranchGit.Failure.self, "a second update refuses while one is stopped") {
            try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true)
        }

        try BranchGit.abort(cwd: repo.clone.path, .rebase)
        #expect(BranchGit.conflict(cwd: repo.clone.path) == nil)
        #expect(try repo.head() == before && repo.branch() == "agent/refund-events")
    }

    @Test func aMergeConflictStopsAndAbortRestoresTheBranch() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("ledger.go", "a\nours\n", in: repo.clone)
        try repo.commit("ledger.go", "a\ntheirs\n", in: repo.origin)
        let before = try repo.head()
        #expect(try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: false)
            == .conflict(BranchGit.Conflict(kind: .merge, files: ["ledger.go"])))
        try BranchGit.abort(cwd: repo.clone.path, .merge)
        #expect(try repo.head() == before)
        #expect(try git(["status", "--porcelain"], in: repo.clone).isEmpty)
    }

    /// A signer or a hook can stop an update with nothing to resolve: that is git's failure, not a conflict.
    @Test(arguments: [(true, "signer"), (false, "signer"), (false, "hook")])
    func anUpdateThatStopsWithoutConflictsIsUndoneAndSaysWhy(rebase: Bool, cause: String) throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("notes.txt", "n\n", in: repo.clone)
        try repo.commit("main.txt", "1\n", in: repo.origin)
        if cause == "hook" {
            try repo.hook("commit-msg", "echo 'no merge messages here' >&2; exit 1")
        } else {
            try git(["config", "commit.gpgsign", "true"], in: repo.clone)
            try git(["config", "gpg.format", "openpgp"], in: repo.clone)
            try git(["config", "gpg.program", "/usr/bin/false"], in: repo.clone)
        }
        let before = try repo.head()

        let failure = #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: rebase)
        }

        #expect(failure?.message.contains(cause == "hook" ? "no merge messages here" : "sign") == true)
        #expect(BranchGit.conflict(cwd: repo.clone.path) == nil)
        #expect(try repo.head() == before && repo.branch() == "agent/refund-events")
        #expect(try git(["status", "--porcelain"], in: repo.clone).isEmpty)
    }

    /// The agent works in the same checkout: a merge it began while Update fetched, resolved and staged, is not Update's to abort.
    @Test(arguments: [true, false])
    func updateLeavesAMergeTheAgentStartedDuringTheFetch(rebase: Bool) throws {
        let repo = try Clone()
        defer { repo.remove() }
        try git(["branch", "side"], in: repo.clone)
        try repo.commit("ledger.go", "a\nours\n", in: repo.clone)
        try git(["switch", "-q", "side"], in: repo.clone)
        try repo.commit("ledger.go", "a\ntheirs\n", in: repo.clone)
        try git(["switch", "-q", "agent/refund-events"], in: repo.clone)
        try repo.commit("main.txt", "1\n", in: repo.origin)
        // Runs in the middle of the fetch.
        let tools = try makeScratchDirectory("tools")
        defer { try? FileManager.default.removeItem(at: tools) }
        let upload = tools.appendingPathComponent("upload-pack")
        try Clone.script(upload, """
            (cd '\(repo.clone.path)' && git merge --no-commit side; printf 'a\\nresolved\\n' > ledger.go; git add ledger.go) </dev/null >/dev/null 2>&1
            exec git upload-pack "$@"
            """)
        try git(["config", "remote.origin.uploadpack", upload.path], in: repo.clone)

        #expect(throws: BranchGit.Failure(message: "A rebase or merge is already in progress here.")) {
            try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: rebase)
        }

        #expect(BranchGit.conflict(cwd: repo.clone.path) == BranchGit.Conflict(kind: .merge, files: []))
        #expect(try String(contentsOf: repo.clone.appendingPathComponent("ledger.go"), encoding: .utf8) == "a\nresolved\n")
    }

    @Test func updateRefusesUncommittedChanges() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try repo.commit("main.txt", "1\n", in: repo.origin)
        try "dirty\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        let before = try repo.head()
        #expect(throws: BranchGit.Failure(message: "Commit or revert the uncommitted changes first.")) {
            try BranchGit.update(cwd: repo.clone.path, base: "main", rebase: true)
        }
        #expect(try repo.head() == before)
    }

    @Test func switchCreateAndRenameBranches() throws {
        let repo = try Clone()
        defer { repo.remove() }
        // A remote branch with no local copy becomes one that tracks it.
        try git(["branch", "sam/payout-ui"], in: repo.origin)
        try BranchGit.fetchAll(cwd: repo.clone.path)
        #expect(try BranchGit.switchBranch(cwd: repo.clone.path, to: "origin/sam/payout-ui") == "sam/payout-ui")
        #expect(try repo.branch() == "sam/payout-ui")
        #expect(try git(["rev-parse", "--abbrev-ref", "@{upstream}"], in: repo.clone).hasPrefix("origin/sam/payout-ui"))
        #expect(try BranchGit.switchBranch(cwd: repo.clone.path, to: "agent/refund-events") == "agent/refund-events")

        try BranchGit.createBranch(cwd: repo.clone.path, name: "agent/refund-events-2")
        #expect(try repo.branch() == "agent/refund-events-2")
        #expect(BranchGit.invalidName("main", cwd: repo.clone.path) == "A branch named “main” already exists.")
        #expect(BranchGit.invalidName("bad..name", cwd: repo.clone.path) != nil)
        #expect(BranchGit.invalidName("-f", cwd: repo.clone.path) != nil)

        try BranchGit.renameBranch(cwd: repo.clone.path, from: "agent/refund-events-2", to: "agent/refunds")
        #expect(try repo.branch() == "agent/refunds")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.renameBranch(cwd: repo.clone.path, from: "agent/refunds", to: "main") }
    }

    @Test func aNewWorktreeTakesAnExistingOrRemoteBranch() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try git(["branch", "baily/ledger-refactor"], in: repo.clone)
        try git(["branch", "sam/payout-ui"], in: repo.origin)
        try BranchGit.fetchAll(cwd: repo.clone.path)

        let local = try GitWorktree.addExisting(repo: repo.clone.path, branch: "baily/ledger-refactor")
        defer { try? git(["worktree", "remove", "--force", local.path], in: repo.clone) }
        #expect(local.branch == "baily/ledger-refactor")
        #expect(try git(["branch", "--show-current"], in: URL(fileURLWithPath: local.path)).hasPrefix("baily/ledger-refactor"))

        let remote = try GitWorktree.addExisting(repo: repo.clone.path, branch: "origin/sam/payout-ui")
        defer { try? git(["worktree", "remove", "--force", remote.path], in: repo.clone) }
        #expect(remote.branch == "sam/payout-ui")
        #expect(try git(["rev-parse", "--abbrev-ref", "sam/payout-ui@{upstream}"], in: repo.clone).hasPrefix("origin/sam/payout-ui"))

        #expect(throws: (any Error).self, "a branch checked out elsewhere is refused") {
            try GitWorktree.addExisting(repo: repo.clone.path, branch: "agent/refund-events")
        }
    }
}
