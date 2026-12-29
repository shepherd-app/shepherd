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

    /// A retryable failure whose hook replants our branch name elsewhere must not delete the
    /// replacement: the foreign branch and its worktree survive, and the add refuses loudly.
    @Test func aReplantedBranchOwnedElsewhereSurvivesAFailedAdd() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let start = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let dest = GitWorktree.destination(repo: repo.path, branch: "agent/replanted")
        let second = repo.appendingPathComponent("wt-second")
        let hooks = repo.appendingPathComponent(".git/hooks")
        try """
            #!/bin/sh
            if [ -n "$SHEPHERD_REPLANT_GUARD" ]; then exit 0; fi
            export SHEPHERD_REPLANT_GUARD=1
            G=/usr/bin/git
            $G -C "\(repo.path)" branch -m agent/replanted agent/stash || true
            $G -C "\(repo.path)" worktree remove --force -- "\(dest)" || true
            $G -C "\(repo.path)" branch agent/replanted \(start) || true
            $G -C "\(repo.path)" worktree add -- "\(second.path)" agent/replanted || true
            echo "MARKER hook-done" >> "\(repo.path)/.git/rt.log" 2>/dev/null || true
            echo "fatal: failed to read stale record under .git/worktrees/agent-replanted" >&2
            exit 1
            """
            .write(to: hooks.appendingPathComponent("post-checkout"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appendingPathComponent("post-checkout").path)
        // Every ref update is logged: a later recreation can heal the ref, but it cannot
        // erase a deletion, so the log proves nothing deleted the replacement.
        try """
            #!/bin/sh
            { echo "state=$1"; cat; } >> "\(repo.path)/.git/rt.log" 2>/dev/null
            exit 0
            """
            .write(to: hooks.appendingPathComponent("reference-transaction"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appendingPathComponent("reference-transaction").path)
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.add(repo: repo.path, branch: "agent/replanted", from: "main")
        }
        let tip = try? git(["rev-parse", "refs/heads/agent/replanted"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(tip == start, "the replacement branch survives")
        let head = try? git(["rev-parse", "HEAD"], in: second).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(head == start, "its worktree stays usable, not dangling")
        #expect(try git(["worktree", "list", "--porcelain"], in: repo).contains(second.path))
        let zeros = String(repeating: "0", count: 40)
        let log = (try? String(contentsOf: repo.appendingPathComponent(".git/rt.log"), encoding: .utf8)) ?? ""
        // Only lines after the hook's own marker count: the hook's rename legitimately
        // deletes the name first, and a later recreation cannot erase a retry's delete.
        let lines = log.split(separator: "\n")
        let tail = lines.lastIndex { $0 == "MARKER hook-done" }.map { lines[$0...].dropFirst() } ?? []
        let deleted = tail.contains {
            let parts = $0.split(separator: " ")
            return parts.count == 3 && parts[0] != zeros && parts[1] == zeros && parts[2] == "refs/heads/agent/replanted"
        }
        #expect(!deleted, "no retry ever deletes the replacement branch")
        try FileManager.default.removeItem(at: hooks.appendingPathComponent("post-checkout"))
        _ = try? git(["worktree", "remove", "--force", second.path], in: repo)
        _ = try? git(["branch", "-D", "agent/replanted"], in: repo)
        _ = try? git(["branch", "-D", "agent/stash"], in: repo)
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
