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
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        #expect(try git(["rev-parse", "agent/refund-events"], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: repo.clone.path, branch: "--force") }
    }

    @Test func firstPublishRequiresAnUnconfiguredAndAbsentDestination() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        _ = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try git(["branch", branch], in: repo.origin)
        try repo.commit("new", "ours", in: repo.clone)
        let before = try git(["rev-parse", branch], in: repo.origin)
        let current = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: current) }
        #expect(try git(["rev-parse", branch], in: repo.origin) == before)
        try git(["fetch", "-q"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: branch) }
        try git(["branch", "--set-upstream-to=origin/\(branch)"], in: repo.clone)
        _ = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try git(["update-ref", "-d", "refs/remotes/origin/\(branch)"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: branch) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
    }

    @Test func commitAndPushRejectsChangedDestinationEvenAfterSuccessfulCommit() throws {
        let repo = try Clone(), replacement = try Clone()
        defer { repo.remove(); replacement.remove() }
        let cwd = repo.clone.path
        let before = try BranchGit.confirmPush(cwd: cwd, branch: repo.branch())
        try repo.commit("file", "committed", in: repo.clone)
        let commit = try repo.head()
        try git(["remote", "set-url", "--push", "origin", replacement.origin.path], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: repo.branch()) }
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.pushCommitted(cwd: cwd, commit: commit, branch: before.branch, amend: false, expected: before)
        }
        #expect(try git(["branch", "--list", before.branch], in: replacement.origin).isEmpty)
        #expect(try repo.head() == commit)
        // Both URLs moved together to another safe origin: only the confirmation catches it.
        try git(["remote", "set-url", "origin", replacement.origin.path], in: repo.clone)
        try git(["remote", "set-url", "--push", "origin", replacement.origin.path], in: repo.clone)
        _ = try BranchGit.confirmPush(cwd: cwd, branch: repo.branch())
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.pushCommitted(cwd: cwd, commit: commit, branch: before.branch, amend: false, expected: before)
        }
        #expect(try git(["branch", "--list", before.branch], in: replacement.origin).isEmpty)
    }

    @Test func changedTrackingOrOriginInvalidatesPushConfirmation() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: expected) }
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty)
        try git(["remote", "set-url", "origin", repo.origin.path], in: repo.clone)
        try git(["branch", "--set-upstream-to=origin/main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: expected) }
        try git(["switch", "-q", "main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: expected) }
    }

    @Test func aSwappedOriginRefusesUntilTheCardReadsAgain() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        // The card read this destination; origin is then swapped for another safe one.
        let shown = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch, expected: shown) }
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty)
        // Reading again binds the new destination, and that push goes through.
        let reread = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: reread)
        #expect(try git(["rev-parse", branch], in: other.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
    }

    @Test func commitAndPushSendsExactlyTheProducedCommit() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        let before = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try "change\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        let commit = try BranchGit.commit(cwd: cwd, paths: ["ledger.go"], message: "Emit refunds", amend: false)
        try BranchGit.pushCommitted(cwd: cwd, commit: commit, branch: branch, amend: false, expected: before)
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    @Test func amendAndPushReplacesOnlyTheConfirmedTip() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let before = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        let commit = try BranchGit.commit(cwd: cwd, paths: [], message: "Better message", amend: true)
        try BranchGit.pushCommitted(cwd: cwd, commit: commit, branch: branch, amend: true, expected: before)
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["log", "-1", "--format=%s", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == "Better message")
    }

    @Test func commitAndPushRefusesAnInterveningCommit() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        let before = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try repo.commit("theirs", "agent\n", in: repo.clone)
        try "ours\n".write(to: repo.clone.appendingPathComponent("ours.txt"), atomically: true, encoding: .utf8)
        let commit = try BranchGit.commit(cwd: cwd, paths: ["ours.txt"], message: "Ours", amend: false)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.pushCommitted(cwd: cwd, commit: commit, branch: branch, amend: false, expected: before)
        }
        #expect(try git(["branch", "--list", branch], in: repo.origin).isEmpty)
    }

    @Test func cardReadRetriesASwapDuringRead() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        var swapped = false
        let read = BranchCardGitReader.stableRead(cwd: cwd, branch: branch, base: "main", changesBase: nil) { _ in
            if !swapped {
                swapped = true
                try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
            }
        }
        let bound = try #require(read.pushConfirmation)
        let fresh = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(bound == fresh)
        try BranchGit.push(cwd: cwd, branch: branch, expected: bound)
        #expect(try git(["rev-parse", branch], in: other.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
    }

    @Test func cardReadBindsNothingWhenCheckoutKeepsMoving() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        var useOther = false
        let read = BranchCardGitReader.stableRead(cwd: cwd, branch: branch, base: "main", changesBase: nil) { _ in
            useOther.toggle()
            try? git(["remote", "set-url", "origin", (useOther ? other.origin : repo.origin).path], in: repo.clone)
        }
        #expect(read.pushConfirmation == nil)
        #expect(read.git.sync?.branch == branch)
    }

    @Test func pushRefusesAnOriginSwapAfterValidation() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .afterValidation {
                    try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
                }
            }
        }
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty)
    }

    @Test func pushRefusesABranchRefSwapAfterValidation() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let published = try git(["rev-parse", branch], in: repo.origin)
        let main = try git(["rev-parse", "main"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .afterValidation {
                    try? git(["update-ref", "refs/heads/\(branch)", main], in: repo.clone)
                }
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == published)
    }

    @Test func pushRefusesAfterAPostGateRefSwapInsteadOfSendingStale() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let published = try git(["rev-parse", branch], in: repo.origin)
        let main = try git(["rev-parse", "main"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTransport {
                    try? git(["update-ref", "refs/heads/\(branch)", main], in: repo.clone)
                }
            }
            Issue.record("expected the moved branch to refuse")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("moved during the push"), "says to review and retry: \(failure.message)")
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == published, "nothing stale is sent")
        #expect(try repo.head() == main, "the swap really landed after the gate")
    }

    @Test func pushIgnoresAPostGateOriginSwap() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTransport {
                try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
                try? git(["remote", "set-url", "--push", "origin", other.origin.path], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "the swapped-in repo receives nothing")
    }

    @Test func firstPublishAfterSwapBindsNoTrackingToReplacement() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTransport {
                    try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
                    try? git(["remote", "set-url", "--push", "origin", other.origin.path], in: repo.clone)
                }
            }
            Issue.record("expected the honest tracking error")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("couldn’t set its upstream"))
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "the swapped-in repo receives nothing")
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
        #expect(try git(["for-each-ref", "--format=%(refname)", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test func pushRefusesLateInsteadOfRewrite() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let published = try git(["rev-parse", branch], in: repo.origin)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTransport {
                    try? git(["config", "url.\(other.origin.path).insteadOf", repo.origin.path], in: repo.clone)
                }
            }
        }
        #expect(try git(["config", "--get", "url.\(other.origin.path).insteadOf"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == repo.origin.path, "the rewrite really landed")
        #expect(try git(["rev-parse", branch], in: repo.origin) == published)
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "no write to the unconfirmed destination")
    }

    @Test func pushRefusesLatePushInsteadOfRewrite() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let published = try git(["rev-parse", branch], in: repo.origin)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTransport {
                    try? git(["config", "url.\(other.origin.path).pushInsteadOf", repo.origin.path], in: repo.clone)
                }
            }
        }
        #expect(try git(["config", "--get", "url.\(other.origin.path).pushInsteadOf"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == repo.origin.path, "the rewrite really landed")
        #expect(try git(["rev-parse", branch], in: repo.origin) == published)
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "no write to the unconfirmed destination")
    }

    @Test func pushAdvancesTheTrackingRef() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        #expect(try git(["rev-parse", "refs/remotes/origin/\(branch)"], in: repo.clone) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    @Test func pushPreservesAConcurrentTrackingRefUpdate() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let main = try git(["rev-parse", "main"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTransport {
                try? git(["update-ref", "refs/remotes/origin/\(branch)", main], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["rev-parse", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == main, "the concurrent update is not overwritten")
    }

    @Test func pushSkipsAdvancingOverAPlantedSymref() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let mainBefore = try git(["rev-parse", "main"], in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTransport {
                try? git(["symbolic-ref", "refs/remotes/origin/\(branch)", "refs/heads/main"], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["symbolic-ref", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/main", "the symref is left untouched, never followed")
        #expect(try git(["rev-parse", "main"], in: repo.clone) == mainBefore, "nothing is written through the symref")
    }

    @Test func pushFailureOnPinnedPathHidesBothURLMarkerSets() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let first = "http://sender:MARKER4@127.0.0.1:1/repo?token=MARKER5"
        let second = "http://sender:MARKER6@127.0.0.1:2/other?token=MARKER7"
        try git(["remote", "set-url", "origin", first], in: repo.clone)
        try git(["remote", "set-url", "--push", "origin", first], in: repo.clone)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: nil) { phase in
                if phase == .beforeTransport {
                    try? git(["remote", "set-url", "origin", second], in: repo.clone)
                    try? git(["remote", "set-url", "--push", "origin", second], in: repo.clone)
                }
            }
            Issue.record("expected the push to fail")
        } catch let failure as BranchGit.Failure {
            for marker in ["MARKER4", "MARKER5", "MARKER6", "MARKER7", "127.0.0.1", "127.0.0.2"] {
                #expect(!failure.message.contains(marker), "leaked \(marker): \(failure.message)")
            }
        }
    }

    @Test func pushSkipsAdvancingOverASymrefPlantedAtBindingTime() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let mainBefore = try git(["rev-parse", "main"], in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTrackingWrite {
                try? git(["symbolic-ref", "refs/remotes/origin/\(branch)", "refs/heads/main"], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["symbolic-ref", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/main")
        #expect(try git(["rev-parse", "main"], in: repo.clone) == mainBefore, "nothing is written through the symref")
    }

    @Test func pushPreservesARefUpdateAtBindingTime() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let main = try git(["rev-parse", "main"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTrackingWrite {
                try? git(["update-ref", "refs/remotes/origin/\(branch)", main], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["rev-parse", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == main)
    }

    @Test func firstPublishSkipsBindingOverASymrefPlantedAtBindingTime() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTrackingWrite {
                    try? git(["symbolic-ref", "refs/remotes/origin/\(branch)", "refs/heads/main"], in: repo.clone)
                }
            }
            Issue.record("expected the honest tracking error")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("couldn’t set its upstream"))
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["symbolic-ref", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/main")
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
    }

    /// W469 F1: A post-commit hook swapping in a sibling refuses. The person approved the
    /// ledger.go commit, so sibling.txt must never ship on that approval, and the remote stays
    /// unchanged. Commit binds the produced object, not post-hook HEAD.
    @Test func commitPushRefusesWhenPostCommitHookSwapsInASibling() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try git(["switch", "-qc", "sibling"], in: repo.clone)
        try repo.commit("sibling.txt", "s\n", in: repo.clone)
        let sibling = try git(["rev-parse", "HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["switch", "-q", branch], in: repo.clone)
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try repo.hook("post-commit", "git reset -q --soft \(sibling)")
        let produced = try BranchGit.commit(cwd: cwd, paths: ["ledger.go"], message: "Emit refunds", amend: false)
        #expect(try repo.head() == sibling, "the hook really swapped HEAD")
        #expect(try git(["rev-parse", produced], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
            == git(["rev-parse", "HEAD@{1}"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines),
            "commit binds the produced object, not post-hook HEAD")
        do {
            try BranchGit.pushCommitted(cwd: cwd, commit: produced, branch: branch, amend: false, expected: expected)
            Issue.record("expected refusal when the hook swapped in a sibling")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("replaced"), "says the commit was replaced: \(failure.message)")
        }
        #expect(throws: (any Error).self, "the remote stays unchanged") {
            try git(["rev-parse", "--verify", branch], in: repo.origin)
        }
    }

    /// W469: ...but a hook replacing HEAD with something that isn't the commit's output
    /// (not a child of the confirmed tip) still refuses, writing nothing.
    @Test func commitPushRefusesWhenPostCommitHookReplacesHEADWithUnrelatedCommit() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try repo.hook("post-commit", "git reset -q --soft HEAD~1")
        let produced = try BranchGit.commit(cwd: cwd, paths: ["ledger.go"], message: "Emit refunds", amend: false)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.pushCommitted(cwd: cwd, commit: produced, branch: branch, amend: false, expected: expected)
        }
        #expect(throws: (any Error).self, "nothing is pushed") {
            try git(["rev-parse", "--verify", branch], in: repo.origin)
        }
    }

    /// W469: A failing pre-push hook's stderr never reaches the failure message.
    @Test func pushFailureWithPrePushHookStaysGeneric() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        try repo.hook("pre-push", "echo MARKERHOOK >&2\nexit 1")
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the hook to reject the push")
        } catch let failure as BranchGit.Failure {
            #expect(!failure.message.contains("MARKERHOOK"), "leaked hook output: \(failure.message)")
            #expect(failure.message.contains("terminal"), "generic message points at a terminal: \(failure.message)")
        }
    }

    /// W469: Even a passing hook with chatty output plus a genuine git rejection stays generic:
    /// hook output can't be separated from git's, so presence (not cause) decides.
    @Test func pushRejectionWithChattyPassingHookStaysGeneric() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try git(["switch", "-q", branch], in: repo.origin)
        try repo.commit("remote.txt", "r\n", in: repo.origin)
        try git(["switch", "-q", "main"], in: repo.origin)
        try repo.commit("more", "ours", in: repo.clone)
        try repo.hook("pre-push", "echo MARKERCHATTER\nexit 0")
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the diverged push to fail")
        } catch let failure as BranchGit.Failure {
            #expect(!failure.message.contains("MARKERCHATTER"), "leaked hook output: \(failure.message)")
            #expect(failure.message.contains("terminal"), "generic message points at a terminal: \(failure.message)")
        }
    }

    /// W469 control: without hooks a rejection still carries git's detail.
    @Test func pushRejectionWithoutHooksKeepsGitDetail() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try git(["switch", "-q", branch], in: repo.origin)
        try repo.commit("remote.txt", "r\n", in: repo.origin)
        try git(["switch", "-q", "main"], in: repo.origin)
        try repo.commit("more", "ours", in: repo.clone)
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the diverged push to fail")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("rejected"), "keeps git's rejection detail: \(failure.message)")
            #expect(!failure.message.contains("terminal"), "not the generic message: \(failure.message)")
        }
    }

    /// W469: A failing pre-commit hook's stderr never reaches the commit error.
    @Test func commitFailureWithPreCommitHookStaysGeneric() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try "a\nB\n".write(to: repo.clone.appendingPathComponent("ledger.go"), atomically: true, encoding: .utf8)
        try repo.hook("pre-commit", "echo MARKERCOMMIT >&2\nexit 1")
        do {
            try BranchGit.commit(cwd: cwd, paths: ["ledger.go"], message: "Emit refunds", amend: false)
            Issue.record("expected the hook to reject the commit")
        } catch let failure as BranchGit.Failure {
            #expect(!failure.message.contains("MARKERCOMMIT"), "leaked hook output: \(failure.message)")
            #expect(failure.message.contains("terminal"), "generic message points at a terminal: \(failure.message)")
        }
    }

    /// W469 control: without hooks a commit failure still carries git's detail.
    @Test func commitFailureWithoutHooksKeepsGitDetail() throws {
        let repo = try Clone()
        defer { repo.remove() }
        #expect(throws: BranchGit.Failure.self) {
            do {
                try BranchGit.commit(cwd: repo.clone.path, paths: ["no-such-file.txt"], message: "x", amend: false)
            } catch let failure as BranchGit.Failure {
                #expect(failure.message.contains("did not match"), "keeps git's detail: \(failure.message)")
                #expect(!failure.message.contains("terminal"), "not the generic message: \(failure.message)")
                throw failure
            }
        }
    }

    /// W469: Redaction also strips the raw configured URL: a pre-rewrite query can carry
    /// secrets the effective URL doesn't.
    @Test func redactionStripsRawPreRewriteQuerySecrets() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        let raw = "http://agent:MARKERRAW1@rewritten.example/repo?token=MARKERRAW2"
        try git(["remote", "set-url", "origin", raw], in: repo.clone)
        try git(["config", "url.\(repo.origin.path).insteadOf", raw], in: repo.clone)
        let validated = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        let redacted = BranchGit.redactedPushFailure(
            BranchGit.Failure(message: "hook said: cannot fetch \(raw); Failed to connect to rewritten.example"),
            branch: branch, cwd: cwd, validated: validated)
        for marker in ["MARKERRAW1", "MARKERRAW2", "rewritten.example"] {
            #expect(!redacted.message.contains(marker), "leaked \(marker): \(redacted.message)")
        }
    }

    /// W469: A first publish only ever creates: a branch appearing after the absence check,
    /// even at an ancestor a plain push would fast-forward onto, refuses instead of adopting.
    @Test func firstPublishRefusesWhenBranchAppearsAfterTheCheck() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let main = try git(["rev-parse", "main"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTransport {
                    try? git(["branch", branch, main], in: repo.origin)
                }
            }
            Issue.record("expected the create-only lease to refuse")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("exists on origin"), "points at fetching first: \(failure.message)")
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == main,
                "the appeared branch is not adopted")
        #expect(throws: (any Error).self) { try git(["rev-parse", "--verify", "refs/remotes/origin/\(branch)"], in: repo.clone) }
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
    }

    /// W469: A pinned mapping of foreign content onto a branch tail (e.g. a pull ref onto the
    /// branch's own tracking ref) is rejected before anything contacts origin.
    @Test func pinnedPullMappingOntoABranchTailIsRejected() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try git(["config", "--add", "remote.origin.fetch", "+refs/pull/8/head:refs/remotes/origin/\(branch)"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: branch) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmSync(cwd: cwd) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchAll(cwd: cwd) }
    }

    /// W469 control: the canonical patterned pull mapping still allows a full first publish.
    @Test func patternedPullMappingsStillAllowPush() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try git(["config", "--add", "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*"], in: repo.clone)
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-list", "--count", "@{upstream}..HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    /// W469: A reference-transaction hook swapping origin mid-push can't get the replacement
    /// marked: a first publish takes back its own record and says the upstream needs binding.
    @Test func firstPublishAfterRefTransactionSwapRemovesItsRecord() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let head = try repo.head()
        let flag = repo.clone.appendingPathComponent(".git/swap.flag")
        let didSwap = repo.clone.appendingPathComponent(".git/did-swap")
        try other.origin.path.write(to: flag, atomically: true, encoding: .utf8)
        try repo.hook("reference-transaction", """
            if [ -f "\(flag.path)" ]; then
              url=$(cat "\(flag.path)"); rm -f "\(flag.path)"
              git remote set-url origin "$url" && git remote set-url --push origin "$url"
              echo swapped > "\(didSwap.path)"
            fi
            exit 0
            """)
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the honest tracking error")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("couldn’t set its upstream"), "says the upstream needs binding: \(failure.message)")
        }
        #expect(FileManager.default.fileExists(atPath: didSwap.path), "the hook ran")
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == head,
                "the validated repo still receives the commit")
        #expect(throws: (any Error).self, "the replacement receives nothing") {
            try git(["rev-parse", "--verify", branch], in: other.origin)
        }
        #expect(throws: (any Error).self, "no tracking ref is left behind") {
            try git(["rev-parse", "--verify", "refs/remotes/origin/\(branch)"], in: repo.clone)
        }
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
    }

    /// W469: ...and a normal push stays silent about the taken-back record (the push landed)
    /// while leaving an honestly missing ref that forces the next operation to rebind.
    @Test func configuredPushAfterRefTransactionSwapRemovesItsRecord() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let head = try repo.head()
        let flag = repo.clone.appendingPathComponent(".git/swap.flag")
        let didSwap = repo.clone.appendingPathComponent(".git/did-swap")
        try other.origin.path.write(to: flag, atomically: true, encoding: .utf8)
        try repo.hook("reference-transaction", """
            if [ -f "\(flag.path)" ]; then
              url=$(cat "\(flag.path)"); rm -f "\(flag.path)"
              git remote set-url origin "$url" && git remote set-url --push origin "$url"
              echo swapped > "\(didSwap.path)"
            fi
            exit 0
            """)
        try BranchGit.push(cwd: cwd, branch: branch)
        #expect(FileManager.default.fileExists(atPath: didSwap.path), "the hook ran")
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == head,
                "the validated repo still receives the commit")
        #expect(throws: (any Error).self, "the replacement receives nothing") {
            try git(["rev-parse", "--verify", branch], in: other.origin)
        }
        #expect(throws: (any Error).self, "no tracking ref claims the replacement holds the commit") {
            try git(["rev-parse", "--verify", "refs/remotes/origin/\(branch)"], in: repo.clone)
        }
        #expect(throws: BranchGit.Failure.self, "the next push must fetch and rebind first") {
            try BranchGit.confirmPush(cwd: cwd, branch: branch)
        }
    }

    /// W469: A tracking advance never follows a symref planted between the check and the write,
    /// even when the compare-and-swap value matches through it: the write lands on the ref
    /// itself, and whatever the symref points at is untouched.
    @Test func trackingAdvanceNeverFollowsASymrefPlantedAtCASTime() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        let tip = try repo.head()
        try git(["update-ref", "refs/remotes/origin/\(branch)-decoy", tip], in: repo.clone)
        try repo.commit("more", "ours", in: repo.clone)
        let validated = try repo.head()
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTrackingCAS {
                try? git(["symbolic-ref", "refs/remotes/origin/\(branch)", "refs/remotes/origin/\(branch)-decoy"], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(try git(["rev-parse", "refs/remotes/origin/\(branch)-decoy"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == tip,
                "nothing is written through the symref")
        #expect(try git(["rev-parse", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == validated)
        #expect(throws: (any Error).self, "the planted symref is replaced by the direct record") {
            try git(["symbolic-ref", "refs/remotes/origin/\(branch)"], in: repo.clone)
        }
    }

    /// W469: A first publish with a symref planted between the check and the write refuses
    /// honestly (a create can never match through a symref), leaving the target untouched.
    @Test func firstPublishNeverFollowsASymrefPlantedAtCASTime() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let mainBefore = try git(["rev-parse", "main"], in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTrackingCAS {
                    try? git(["symbolic-ref", "refs/remotes/origin/\(branch)", "refs/heads/main"], in: repo.clone)
                }
            }
            Issue.record("expected the honest tracking error")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("couldn’t set its upstream"))
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone))
        #expect(try git(["rev-parse", "main"], in: repo.clone) == mainBefore, "nothing is written through the symref")
        #expect(try git(["symbolic-ref", "refs/remotes/origin/\(branch)"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/main")
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
    }

    /// W469: The transport chains the user's pre-push with origin's identity and forwards
    /// its input, so origin-specific hooks run as before.
    @Test func pushLetsOriginSpecificPrePushHooksRun() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let head = try repo.head()
        let record = repo.clone.appendingPathComponent(".git/hook-args")
        try repo.hook("pre-push", "echo \"name=$1 url=$2\" > \"\(record.path)\"\ncat >> \"\(record.path)\"\nexit 0")
        try BranchGit.push(cwd: cwd, branch: branch)
        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.first == "name=origin url=\(repo.origin.path)")
        #expect(lines.count == 2 && lines[1].hasPrefix("HEAD \(head) refs/heads/\(branch)"),
                "the update line is forwarded: \(lines)")
    }

    /// W469: A chained pre-push rejection still rejects: the user's hook runs, nothing is sent.
    @Test func pushHonorsAChainedPrePushRejection() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try repo.hook("pre-push", "exit 1")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
        #expect(try git(["branch", "--list", branch], in: repo.origin).isEmpty, "nothing is sent")
    }

    /// W469: An up-to-date push still chains the user's hook (with empty input) and succeeds.
    @Test func pushUpToDateStillChainsTheUsersHook() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        let record = repo.clone.appendingPathComponent(".git/hook-args")
        try repo.hook("pre-push", "echo \"name=$1 url=$2\" > \"\(record.path)\"\ncat >> \"\(record.path)\"\nexit 0")
        try BranchGit.push(cwd: cwd, branch: branch)
        #expect(try String(contentsOf: record, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            == "name=origin url=\(repo.origin.path)", "the hook ran with empty input")
    }

    /// W469: An origin swap landing inside the tracking write takes back our record silently:
    /// the push landed, and the missing ref forces the next operation to rebind honestly.
    @Test func configuredPushAfterSwapAtCASTimeRemovesItsRecord() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let head = try repo.head()
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
            if phase == .beforeTrackingCAS {
                try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
                try? git(["remote", "set-url", "--push", "origin", other.origin.path], in: repo.clone)
            }
        }
        #expect(try git(["rev-parse", branch], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines) == head,
                "the validated repo still receives the commit")
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "the replacement receives nothing")
        #expect(throws: (any Error).self, "no tracking ref claims the replacement holds the commit") {
            try git(["rev-parse", "--verify", "refs/remotes/origin/\(branch)"], in: repo.clone)
        }
    }

    /// W469: ...and a first publish with the same interleave says the upstream needs binding.
    @Test func firstPublishAfterSwapAtCASTimeRemovesItsRecordAndSaysSo() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        let expected = try BranchGit.confirmPush(cwd: cwd, branch: branch)
        do {
            try BranchGit.push(cwd: cwd, branch: branch, expected: expected) { phase in
                if phase == .beforeTrackingCAS {
                    try? git(["remote", "set-url", "origin", other.origin.path], in: repo.clone)
                    try? git(["remote", "set-url", "--push", "origin", other.origin.path], in: repo.clone)
                }
            }
            Issue.record("expected the honest tracking error")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("couldn’t set its upstream"), "says the upstream needs binding: \(failure.message)")
        }
        #expect(try git(["rev-parse", branch], in: repo.origin) == git(["rev-parse", "HEAD"], in: repo.clone),
                "the validated repo still receives the commit")
        #expect(try git(["branch", "--list", branch], in: other.origin).isEmpty, "the replacement receives nothing")
        #expect(throws: (any Error).self, "no tracking ref is left behind") {
            try git(["rev-parse", "--verify", "refs/remotes/origin/\(branch)"], in: repo.clone)
        }
        #expect(throws: (any Error).self) { try git(["config", "--get", "branch.\(branch).remote"], in: repo.clone) }
    }

    @Test func pushHonorsStableURLRewriting() throws {
        let repo = try Clone(), other = try Clone()
        defer { repo.remove(); other.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        let published = try git(["rev-parse", branch], in: repo.origin)
        try repo.commit("more", "ours", in: repo.clone)
        try git(["config", "url.\(other.origin.path).insteadOf", repo.origin.path], in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        let head = try repo.head()
        #expect(try git(["rev-parse", branch], in: other.origin).trimmingCharacters(in: .whitespacesAndNewlines) == head)
        #expect(try git(["rev-parse", branch], in: repo.origin) == published)
    }

    @Test func pushRefusesRewritingWithoutAFixpoint() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        // The base extends the prefix, so the rules rewrite their own output: no stable target.
        try git(["config", "url.\(repo.origin.path)/sub.insteadOf", repo.origin.path], in: repo.clone)
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the push to fail closed")
        } catch let failure as BranchGit.Failure {
            #expect(failure.message.contains("Check the origin push destination"))
        }
        #expect(try git(["branch", "--list", branch], in: repo.origin).isEmpty)
    }

    @Test func pushFailureHidesOriginMarkers() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try repo.commit("new", "ours", in: repo.clone)
        try BranchGit.push(cwd: cwd, branch: branch)
        try repo.commit("more", "ours", in: repo.clone)
        let marked = "http://sender:MARKER1@127.0.0.1:1/repo?token=MARKER2"
        try git(["remote", "set-url", "origin", marked], in: repo.clone)
        try git(["remote", "set-url", "--push", "origin", marked], in: repo.clone)
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the push to fail")
        } catch let failure as BranchGit.Failure {
            #expect(!failure.message.contains("MARKER1") && !failure.message.contains("MARKER2"))
            #expect(!failure.message.contains("127.0.0.1"))
        }
    }

    @Test func firstPublishCheckHidesOriginMarkers() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path, branch = try repo.branch()
        try git(["remote", "set-url", "origin", repo.clone.path + "-MARKER3-missing"], in: repo.clone)
        do {
            try BranchGit.push(cwd: cwd, branch: branch)
            Issue.record("expected the push to fail")
        } catch let failure as BranchGit.Failure {
            #expect(!failure.message.contains("MARKER3"))
        }
    }

    @Test func trackingAnotherBranchOrMissingTipDoesNotPush() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branch = try repo.branch()
        try git(["branch", "--set-upstream-to=origin/main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: branch) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
        try git(["config", "branch.\(branch).merge", "refs/heads/\(branch)"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmPush(cwd: cwd, branch: branch) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: branch) }
        #expect(try git(["branch", "--list", branch], in: repo.origin).isEmpty)
    }

    /// "Fetched 2m ago" is about the branch's own upstream: a fetch of the base alone says nothing of it.
    @Test func theFetchAgeIsTheBranchsOwn() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: cwd, branch: repo.branch())
        try git(["fetch", "-q", "origin", "main"], in: repo.clone)
        #expect(BranchCardGitReader.status(cwd: cwd, base: "main", changesBase: nil).fetchedAt == nil)
        try git(["fetch", "-q", "origin"], in: repo.clone)
        #expect(BranchCardGitReader.status(cwd: cwd, base: "main", changesBase: nil).fetchedAt != nil)
    }

    /// The age follows the upstream's remote branch, not the local name tracking it.
    @Test func fetchAgeFollowsAnAliasedUpstream() throws {
        let repo = try Clone()
        defer { repo.remove() }
        // Local `agent/refund-events` tracks origin's `main` under another name.
        try git(["branch", "--set-upstream-to=origin/main"], in: repo.clone)
        try git(["fetch", "-q", "origin"], in: repo.clone)
        #expect(BranchCardGitReader.status(cwd: repo.clone.path, base: "main", changesBase: nil).fetchedAt != nil)
    }

    /// The same branch name fetched from another remote is not this upstream's fetch, even at the same tip.
    @Test func fetchAgeIgnoresAnotherRemotesSameNamedBranch() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: cwd, branch: repo.branch())
        let second = try makeScratchDirectory("second")
        defer { try? FileManager.default.removeItem(at: second) }
        try git(["clone", "-q", "--bare", repo.origin.path, second.path], in: second.deletingLastPathComponent())
        try git(["remote", "add", "second", second.path], in: repo.clone)
        try git(["fetch", "-q", "second"], in: repo.clone)
        // Same tip on both remotes: only the URL tells whose fetch this was.
        #expect(try git(["rev-parse", "refs/remotes/origin/agent/refund-events"], in: repo.clone)
            == git(["rev-parse", "refs/remotes/second/agent/refund-events"], in: repo.clone))
        #expect(BranchCardGitReader.status(cwd: cwd, base: "main", changesBase: nil).fetchedAt == nil)
        try git(["fetch", "-q", "origin"], in: repo.clone)
        #expect(BranchCardGitReader.status(cwd: cwd, base: "main", changesBase: nil).fetchedAt != nil)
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

    @Test func unsafeFetchMappingsFailBeforeContact() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let cwd = repo.clone.path
        let expected = try BranchGit.confirmSync(cwd: cwd)
        try git(["branch", "victim"], in: repo.clone)
        try repo.commit("main.txt", "changed\n", in: repo.origin)
        try git(["config", "--add", "remote.origin.fetch", "+refs/heads/main:refs/heads/victim"], in: repo.clone)
        try git(["config", "remote.origin.uploadpack", "touch contacted; git upload-pack"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchBase(cwd: cwd, base: "main") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchAll(cwd: cwd) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.update(cwd: cwd, base: "main", rebase: true) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        #expect(!FileManager.default.fileExists(atPath: cwd + "/contacted"))
        #expect(try repo.head("victim") == expected.head)
        #expect(try repo.head("origin/main") == expected.head)
    }

    @Test func pullUsesCanonicalBranchWithCollidingTagAndChecksPostconditions() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmSync(cwd: cwd) }
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let branch = try repo.branch()
        try git(["tag", branch], in: repo.clone)
        try git(["switch", "-q", branch], in: repo.origin)
        try repo.commit("next", "next\n", in: repo.origin)
        try BranchGit.fetchAll(cwd: cwd)
        let expected = try BranchGit.confirmSync(cwd: cwd)
        #expect(expected.branch == branch && expected.tip != expected.head)
        try git(["config", "branch.\(branch).mergeOptions", "--squash"], in: repo.clone)
        try git(["config", "remote.origin.uploadpack", "touch contacted; git upload-pack"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.update(cwd: cwd, base: "main", rebase: false) }
        #expect(!FileManager.default.fileExists(atPath: cwd + "/contacted"))
        #expect(try git(["status", "--porcelain"], in: repo.clone).isEmpty)
        #expect(try repo.head() == expected.head)
        try git(["config", "--unset", "remote.origin.uploadpack"], in: repo.clone)
        try git(["config", "--unset", "branch.\(branch).mergeOptions"], in: repo.clone)
        #expect(try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) == .done)
        #expect(try repo.head() == expected.tip)
        #expect(try repo.head("refs/tags/" + branch) == expected.head)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
    }

    @Test func confirmationRejectsURLWhitespaceAndChangedRemoteTip() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let expected = try BranchGit.confirmSync(cwd: cwd)
        let other = repo.clone.appendingPathComponent(".git/other ")
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: repo.origin)
        let plain = repo.clone.appendingPathComponent(".git/other")
        try FileManager.default.createSymbolicLink(at: plain, withDestinationURL: repo.origin)
        try git(["remote", "set-url", "origin", plain.path], in: repo.clone)
        let snapshot = try BranchGit.confirmSync(cwd: cwd)
        try git(["remote", "set-url", "origin", other.path], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: snapshot, method: .pull) }
        try git(["remote", "set-url", "origin", repo.origin.path], in: repo.clone)
        try git(["switch", "-q", expected.branch], in: repo.origin)
        try repo.commit("next", "next\n", in: repo.origin)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        #expect(try repo.head() == expected.head)
        let refreshed = try BranchGit.confirmSync(cwd: cwd)
        try repo.hook("post-merge", "git commit --allow-empty -qm extra")
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: refreshed, method: .pull) }
        #expect(try repo.head("HEAD~1") == refreshed.tip)
    }

    @Test func updateRejectsChangedBranchOrBaseSinceConfirmation() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let expected = try BranchGit.confirmUpdate(cwd: cwd, base: "main")
        let head = try repo.head()
        let branch = try repo.branch()
        try git(["switch", "-qc", "same-tip"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: cwd, base: "main", rebase: false, confirmation: expected)
        }
        try git(["switch", "-q", branch], in: repo.clone)
        try repo.commit("new", "remote change\n", in: repo.origin)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: cwd, base: "main", rebase: true, confirmation: expected)
        }
        #expect(try repo.head() == head)
        #expect(try repo.head("origin/main") != head)
    }

    @Test func pullCannotMergeDivergedTipsOrUseAnotherUpstream() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let branch = try repo.branch()
        try git(["switch", "-q", branch], in: repo.origin)
        try repo.commit("theirs", "theirs\n", in: repo.origin)
        try repo.commit("mine", "mine\n", in: repo.clone)
        try BranchGit.fetchAll(cwd: cwd)
        let expected = try BranchGit.confirmSync(cwd: cwd)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .pull) }
        try git(["config", "branch.\(branch).merge", "refs/heads/main"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: cwd, expected: expected, method: .merge) }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.confirmSync(cwd: cwd) }
        #expect(try repo.head() == expected.head)
        #expect(try git(["status", "--porcelain"], in: repo.clone).isEmpty)
    }

    @Test func syncRejectsDeletedUpstreamWithoutChangingCheckout() throws {
        let repo = try Clone()
        defer { repo.remove() }
        try BranchGit.push(cwd: repo.clone.path, branch: "agent/refund-events")
        let expected = try BranchGit.confirmSync(cwd: repo.clone.path)
        try git(["branch", "-d", expected.branch], in: repo.origin)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.sync(cwd: repo.clone.path, expected: expected, method: .pull) }
        #expect(try repo.head() == expected.head)
        #expect(throws: (any Error).self) { try git(["show-ref", "--verify", "refs/heads/" + expected.branch], in: repo.origin) }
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

        // A base only this checkout has was never going to be fetched.
        try git(["branch", "local-base", "origin/main"], in: repo.clone)
        #expect(try BranchGit.update(cwd: repo.clone.path, base: "local-base", rebase: true, requiresFetch: true) == .done)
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

    @Test func branchShortcutsTagsAndMissingRefsFailClosedOnSwitchCreateRenameAndWorktree() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try git(["branch", "remote-only"], in: repo.origin)
        try BranchGit.fetchAll(cwd: cwd)
        try git(["branch", "local-only"], in: repo.clone)
        try git(["tag", "only-tag"], in: repo.clone)
        try git(["switch", "-q", "main"], in: repo.clone)
        try git(["switch", "-q", "agent/refund-events"], in: repo.clone)
        // `@{-1}` now expands to `main` in git; every branch API must refuse it.
        #expect(BranchGit.invalidName("@{-1}", cwd: cwd) != nil)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.switchBranch(cwd: cwd, to: "@{-1}") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.createBranch(cwd: cwd, name: "@{-1}") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.renameBranch(cwd: cwd, from: "@{-1}", to: "renamed") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.push(cwd: cwd, branch: "@{-1}") }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.add(repo: cwd, branch: "@{-1}") }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.addExisting(repo: cwd, branch: "@{-1}") }
        #expect(try repo.branch() == "agent/refund-events")

        // No DWIM remote-guess on local names, no tag detach, and no local fallback for missing `origin/<name>`.
        #expect(throws: BranchGit.Failure.self) { try BranchGit.switchBranch(cwd: cwd, to: "remote-only") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.switchBranch(cwd: cwd, to: "only-tag") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.switchBranch(cwd: cwd, to: "origin/local-only") }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.addExisting(repo: cwd, branch: "remote-only") }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.addExisting(repo: cwd, branch: "only-tag") }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.addExisting(repo: cwd, branch: "origin/local-only") }
        #expect(throws: (any Error).self) { try git(["show-ref", "--verify", "refs/heads/remote-only"], in: repo.clone) }
        #expect(try repo.branch() == "agent/refund-events")

        // Parent/child ref conflicts and unreadable directories fail closed in invalidName.
        #expect(BranchGit.invalidName("agent", cwd: cwd) != nil)
        #expect(BranchGit.invalidName("main/sub", cwd: cwd) != nil)
        let nonRepo = try makeScratchDirectory("not-git")
        defer { try? FileManager.default.removeItem(at: nonRepo) }
        #expect(BranchGit.invalidName("valid-name", cwd: nonRepo.path) != nil)

        // Switch, create, and rename all refuse while a merge conflict is in progress.
        try repo.commit("ledger.go", "a\nours\n", in: repo.clone)
        try repo.commit("ledger.go", "a\ntheirs\n", in: repo.origin)
        _ = try BranchGit.update(cwd: cwd, base: "main", rebase: false)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.switchBranch(cwd: cwd, to: "main") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.createBranch(cwd: cwd, name: "during-merge") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.renameBranch(cwd: cwd, from: "agent/refund-events", to: "during-merge") }
        try BranchGit.abort(cwd: cwd, .merge)
    }

    @Test func danglingOriginSymrefIsBlockedBeforeFetchAndForcePushedOriginBranchesStillFetch() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try git(["branch", "poison"], in: repo.origin)
        try git(["symbolic-ref", "refs/remotes/origin/poison", "refs/heads/victim"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchBase(cwd: cwd, base: "poison") }
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchAll(cwd: cwd) }
        #expect(!GitWorktree.fetch(repo: cwd, branch: "poison"))
        #expect(throws: (any Error).self) { try git(["show-ref", "--verify", "refs/heads/victim"], in: repo.clone) }

        // Remove the poisoned symref, rewrite a remote branch, and verify guarded fetches still update remote-tracking refs.
        try git(["update-ref", "--no-deref", "-d", "refs/remotes/origin/poison"], in: repo.clone)
        try BranchGit.fetchAll(cwd: cwd)
        try git(["switch", "-q", "poison"], in: repo.origin)
        try git(["commit", "-q", "--amend", "--allow-empty", "-m", "rewritten"], in: repo.origin)
        let rewritten = try git(["rev-parse", "HEAD"], in: repo.origin).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["switch", "-q", "main"], in: repo.origin)
        try BranchGit.fetchAll(cwd: cwd)
        #expect(try repo.head("refs/remotes/origin/poison") == rewritten)
    }

    @Test func requireOriginAndGitWorktreeFetchAndCardReaderFailClosed() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try git(["branch", "release"], in: repo.clone)
        try git(["tag", "tagged-base"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.confirmUpdate(cwd: cwd, base: "release", requireOrigin: true)
        }
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.update(cwd: cwd, base: "release", rebase: true, requiresFetch: true, requireOrigin: true)
        }
        #expect(throws: BranchGit.Failure.self) {
            try BranchGit.confirmUpdate(cwd: cwd, base: "agent/refund-events")
        }
        #expect(!BranchGit.hasOriginRef(cwd: cwd, base: "main~0"))
        #expect(BranchCardGitReader.read(cwd: cwd, base: "tagged-base").base == nil)
        #expect(BranchCardGitReader.read(cwd: cwd, base: "origin/release").base == nil)

        // Custom origin mapping is also rejected by GitWorktree.fetch before contacting origin.
        let head = try repo.head()
        try git(["branch", "victim"], in: repo.clone)
        try repo.commit("main.txt", "changed\n", in: repo.origin)
        try git(["config", "--add", "remote.origin.fetch", "+refs/heads/main:refs/heads/victim"], in: repo.clone)
        try git(["config", "remote.origin.uploadpack", "touch contacted; git upload-pack"], in: repo.clone)
        #expect(!GitWorktree.fetch(repo: cwd, branch: "main"))
        #expect(!FileManager.default.fileExists(atPath: cwd + "/contacted"))
        #expect(try repo.head("victim") == head)
    }

    /// F1: Benign extra origin fetch mappings (e.g. GitHub PR refs or negative refspecs) keep
    /// Update, Sync, and Fetch working, while branch-aliasing mappings still fail closed before contact.
    @Test func benignExtraOriginFetchMappingsWorkWhileAliasingMappingsFailClosed() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        try BranchGit.push(cwd: cwd, branch: "agent/refund-events")
        try git(["config", "--add", "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*"], in: repo.clone)
        try git(["config", "--add", "remote.origin.fetch", "^refs/heads/archived/*"], in: repo.clone)

        try repo.commit("main.txt", "1\n", in: repo.origin)
        try BranchGit.fetchBase(cwd: cwd, base: "main")
        try BranchGit.fetchAll(cwd: cwd)
        #expect(GitWorktree.fetch(repo: cwd, branch: "main"))
        let confirmed = try BranchGit.confirmUpdate(cwd: cwd, base: "main")
        #expect(try BranchGit.update(cwd: cwd, base: "main", rebase: true, confirmation: confirmed) == .done)
        #expect(try repo.head() == repo.head("refs/remotes/origin/main"))

        // Sync also works with benign extra fetch mappings.
        try BranchGit.push(cwd: cwd, branch: "agent/refund-events")
        try git(["switch", "-q", "agent/refund-events"], in: repo.origin)
        try repo.commit("remote.txt", "r\n", in: repo.origin)
        try git(["switch", "-q", "main"], in: repo.origin)
        try BranchGit.fetchBase(cwd: cwd, base: "agent/refund-events")
        let syncConfirm = try BranchGit.confirmSync(cwd: cwd)
        #expect(try BranchGit.sync(cwd: cwd, expected: syncConfirm, method: .pull) == .done)
        #expect(try repo.head() == syncConfirm.tip)

        // Remapping a different branch onto `origin/main` is still rejected before contact.
        try git(["config", "--add", "remote.origin.fetch", "+refs/heads/evil:refs/remotes/origin/main"], in: repo.clone)
        try git(["config", "remote.origin.uploadpack", "touch contacted; git upload-pack"], in: repo.clone)
        #expect(throws: BranchGit.Failure.self) { try BranchGit.fetchBase(cwd: cwd, base: "main") }
        #expect(!GitWorktree.fetch(repo: cwd, branch: "main"))
        #expect(!FileManager.default.fileExists(atPath: cwd + "/contacted"))
    }

    /// F2: Untracked scratch files do not block Update or Sync and remain intact afterward.
    @Test func untrackedFilesDoNotBlockUpdateOrSync() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let scratch = repo.clone.appendingPathComponent("notes.md")
        try "scratch notes\n".write(to: scratch, atomically: true, encoding: .utf8)

        try repo.commit("main.txt", "1\n", in: repo.origin)
        #expect(try BranchGit.update(cwd: cwd, base: "main", rebase: true) == .done)
        #expect(try String(contentsOf: scratch, encoding: .utf8) == "scratch notes\n")

        try BranchGit.push(cwd: cwd, branch: "agent/refund-events")
        try git(["switch", "-q", "agent/refund-events"], in: repo.origin)
        try repo.commit("remote.txt", "2\n", in: repo.origin)
        try git(["switch", "-q", "main"], in: repo.origin)
        try BranchGit.fetchBase(cwd: cwd, base: "agent/refund-events")
        let syncConfirm = try BranchGit.confirmSync(cwd: cwd)
        #expect(try BranchGit.sync(cwd: cwd, expected: syncConfirm, method: .pull) == .done)
        #expect(try repo.head() == syncConfirm.tip)
        #expect(try String(contentsOf: scratch, encoding: .utf8) == "scratch notes\n")
    }

    /// F3: When an existing branch and a tag share the same name at different commits, both
    /// `GitWorktree.addExisting` and `BranchGit.switchBranch` attach to `refs/heads/<name>` at
    /// the branch tip rather than detaching at the tag.
    @Test func existingBranchSharingNameWithTagStaysAttachedToBranchTip() throws {
        let repo = try Clone()
        defer { repo.remove() }
        let cwd = repo.clone.path
        let branchCommit = try repo.head()
        try git(["branch", "release", branchCommit], in: repo.clone)
        try repo.commit("newer.txt", "newer\n", in: repo.clone)
        let tagCommit = try repo.head()
        try git(["tag", "-a", "release", "-m", "v1", tagCommit], in: repo.clone)
        #expect(branchCommit != tagCommit)

        let added = try GitWorktree.addExisting(repo: cwd, branch: "release")
        defer { try? git(["worktree", "remove", "--force", added.path], in: repo.clone) }
        let wt = URL(fileURLWithPath: added.path)
        #expect(added.branch == "release")
        #expect(try git(["symbolic-ref", "--quiet", "--no-recurse", "HEAD"], in: wt).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/release")
        #expect(try git(["rev-parse", "HEAD"], in: wt).trimmingCharacters(in: .whitespacesAndNewlines) == branchCommit)

        try git(["worktree", "remove", "--force", added.path], in: repo.clone)
        #expect(try BranchGit.switchBranch(cwd: cwd, to: "release") == "release")
        #expect(try git(["symbolic-ref", "--quiet", "--no-recurse", "HEAD"], in: repo.clone).trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/release")
        #expect(try repo.head() == branchCommit)
    }
}
