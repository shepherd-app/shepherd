import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// `GitWorktree.add` resolves its base before creating anything and never touches a ref or a
/// checkout it did not make: missing git metadata or a stale required commit refuses with no
/// branch, no folder and nothing cleaned, with or without a checkout.
@Suite(.integrationTimeLimit)
struct GitWorktreeAddTests {
    @Test func addWithoutGitMetadataRefusesBeforeCreatingAnything() throws {
        let plain = try makeScratchDirectory("plain")
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.add(repo: plain.path, branch: "agent/new") }
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: plain.path, branch: "agent/new")))
        #expect(!GitWorktree.branchContains(repo: plain.path, branch: "main", commit: String(repeating: "1", count: 40)))

        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/new", from: "no/such-branch")
        }
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/new", requiring: "not-a-commit")
        }
        let branches = try git(["branch", "--list", "agent/new"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(branches.isEmpty, "no branch was made for a refused base")
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: "agent/new")))
    }

    @Test func addHonorsRequiringWithCheckoutFalse() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let base = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        try "more\n".write(to: repo.appendingPathComponent("more.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: repo)
        _ = try git(["commit", "-qm", "second"], in: repo)
        let tip = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)

        let path = try GitWorktree.add(repo: repo.path, branch: "agent/nocheckout", checkout: false, requiring: base)
        defer {
            _ = try? git(["worktree", "remove", "--force", path], in: repo)
            _ = try? git(["branch", "-D", "agent/nocheckout"], in: repo)
        }
        #expect(FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")))
        #expect(!FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("README.md")),
                "nothing is checked out")
        #expect(try git(["rev-parse", "refs/heads/agent/nocheckout"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == tip)

        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/refused", checkout: false,
                                requiring: String(repeating: "0", count: 40))
        }
        let branches = try git(["branch", "--list", "agent/refused"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(branches.isEmpty, "no branch was made for a refused start")
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: "agent/refused")))
    }

    @Test func addLeavesAPreExistingBranchAlone() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let before = try git(["rev-parse", "refs/heads/main"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["branch", "agent/taken", "main"], in: repo)
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/taken", from: "main")
        }
        #expect(try git(["rev-parse", "refs/heads/agent/taken"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == before)
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: "agent/taken")))
    }

    @Test func concurrentAddsAndBaseMovesLeaveEveryBranchWhole() async throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        // Base tips the main branch names over the test: every new branch must start at one of
        // these, never at torn state, however the adds interleave with the moves.
        let locked = Locked(try [git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)])
        let names = (0..<8).map { "agent/race-\($0)" }
        try await withThrowingTaskGroup(of: String.self) { group in
            for name in names {
                group.addTask {
                    try GitWorktree.add(repo: repo.path, branch: name, from: "main")
                }
            }
            group.addTask {
                for step in 0..<8 {
                    try "move \(step)\n".write(to: repo.appendingPathComponent("move.txt"), atomically: true, encoding: .utf8)
                    _ = try git(["add", "move.txt"], in: repo)
                    _ = try git(["commit", "-qm", "move \(step)"], in: repo)
                    let oid = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
                    locked.withValue { $0.append(oid) }
                }
                return ""
            }
            var paths: [String] = []
            for try await path in group where !path.isEmpty { paths.append(path) }
            #expect(paths.count == names.count, "every concurrent add lands")
            let tips = Set(locked.withValue { $0 })
            for name in names {
                let tip = try git(["rev-parse", "refs/heads/\(name)"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(tips.contains(tip), "\(name) starts at a base tip it actually named")
                _ = try? git(["worktree", "remove", "--force", GitWorktree.destination(repo: repo.path, branch: name)], in: repo)
                _ = try? git(["branch", "-D", name], in: repo)
            }
        }
    }

    @Test func aBranchAdvancedDuringAFailedAddSurvivesCleanup() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try "second\n".write(to: repo.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: repo)
        _ = try git(["commit", "-qm", "second"], in: repo)
        let start = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        try "third\n".write(to: repo.appendingPathComponent("third.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: repo)
        _ = try git(["commit", "-qm", "third"], in: repo)
        let newer = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["reset", "--hard", start], in: repo)
        // A concurrent writer inside the add itself: the hook moves the new branch past the
        // resolved start, then fails retryably — cleanup must leave the newer commit alone.
        let hooks = repo.appendingPathComponent(".git/hooks")
        try """
            #!/bin/sh
            /usr/bin/git -C "\(repo.path)" update-ref "refs/heads/agent/raced" "\(newer)"
            echo ran >> "\(repo.path)/hook.log"
            echo "fatal: failed to read stale record under .git/worktrees/agent-raced" >&2
            exit 1
            """
            .write(to: hooks.appendingPathComponent("post-checkout"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appendingPathComponent("post-checkout").path)
        let failure = #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/raced", from: "main")
        }
        #expect(failure?.message.contains("already exists") == true, "the retry meets the kept branch and stops")
        let runs = try String(contentsOf: repo.appendingPathComponent("hook.log"), encoding: .utf8).split(separator: "\n").count
        #expect(runs == 1, "the first attempt failed retryably, so cleanup ran exactly once")
        #expect(try git(["rev-parse", "refs/heads/agent/raced"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == newer,
                "the newer commit survives cleanup")
        try FileManager.default.removeItem(at: hooks.appendingPathComponent("post-checkout"))
        _ = try? git(["worktree", "remove", "--force", GitWorktree.destination(repo: repo.path, branch: "agent/raced")], in: repo)
        _ = try? git(["branch", "-D", "agent/raced"], in: repo)
    }

    @Test func aPreExistingBranchAtTheSameTipIsNeverTouched() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let tip = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["branch", "agent/taken", tip], in: repo)
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/taken", from: "main")
        }
        #expect(try git(["rev-parse", "refs/heads/agent/taken"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == tip)
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: "agent/taken")))
    }

    @Test func cleanupRemovesOnlyAProvenOwnCreation() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let first = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        try "more\n".write(to: repo.appendingPathComponent("more.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: repo)
        _ = try git(["commit", "-qm", "second"], in: repo)
        let second = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        func tip(_ branch: String) -> String? {
            try? git(["rev-parse", "refs/heads/\(branch)"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Our own creation (a branch made at the expected tip after verified absence): removed.
        _ = try git(["branch", "agent/own", first], in: repo)
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/own", expected: first, presenceBefore: .absent)
        #expect(GitWorktree.branchPresence(repo: repo.path, branch: "agent/own") == .absent)

        // Advanced after creation: the newer tip survives.
        _ = try git(["branch", "agent/moved", first], in: repo)
        _ = try git(["update-ref", "refs/heads/agent/moved", second], in: repo)
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/moved", expected: first, presenceBefore: .absent)
        #expect(tip("agent/moved") == second)

        // Pre-existing at the same tip, or presence unknown: never touched.
        _ = try git(["branch", "agent/old", first], in: repo)
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/old", expected: first, presenceBefore: .present)
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/old", expected: first, presenceBefore: .unknown)
        #expect(tip("agent/old") == first)

        // Bare plumbing writes no reflog subject: not our creation, left intact.
        _ = try git(["update-ref", "refs/heads/agent/raw", first], in: repo)
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/raw", expected: first, presenceBefore: .absent)
        #expect(tip("agent/raw") == first)

        // A missing branch is a no-op, and presence reads both ways plus unknown.
        GitWorktree.removeOwnBranch(repo: repo.path, branch: "agent/ghost", expected: first, presenceBefore: .absent)
        #expect(GitWorktree.branchPresence(repo: repo.path, branch: "agent/old") == .present)
        #expect(GitWorktree.branchPresence(repo: repo.path, branch: "agent/ghost") == .absent)
        let plain = try makeScratchDirectory("plain")
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(GitWorktree.branchPresence(repo: plain.path, branch: "agent/old") == .unknown)
    }

    @Test func addFromAnIDOrTagStartsExactlyThere() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try "more\n".write(to: repo.appendingPathComponent("more.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: repo)
        _ = try git(["commit", "-qm", "second"], in: repo)
        let first = try git(["rev-parse", "HEAD~1"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["tag", "v1", first], in: repo)

        let fromID = try GitWorktree.add(repo: repo.path, branch: "agent/from-id", from: first)
        defer {
            _ = try? git(["worktree", "remove", "--force", fromID], in: repo)
            _ = try? git(["branch", "-D", "agent/from-id"], in: repo)
        }
        #expect(try git(["rev-parse", "refs/heads/agent/from-id"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == first)

        let fromTag = try GitWorktree.add(repo: repo.path, branch: "agent/from-tag", from: "v1")
        defer {
            _ = try? git(["worktree", "remove", "--force", fromTag], in: repo)
            _ = try? git(["branch", "-D", "agent/from-tag"], in: repo)
        }
        #expect(try git(["rev-parse", "refs/heads/agent/from-tag"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == first)
    }
}
