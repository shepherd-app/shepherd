import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// `GitWorktree.addExisting` never force-removes a checkout or deletes a branch: a hook or a
/// concurrent replacement that breaks attachment fails loudly with everything left in place.
@Suite(.integrationTimeLimit)
struct GitWorktreeAddExistingTests {
    /// A scratch repo whose `origin` carries `feat` with no local copy.
    private func makeRepoWithOrigin() throws -> URL {
        let origin = try makeScratchDirectory("origin-remote").appendingPathComponent("origin")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        _ = try git(["init", "--bare", "--initial-branch=main", "."], in: origin)
        let repo = try makeScratchRepo()
        _ = try git(["remote", "add", "origin", origin.path], in: repo)
        _ = try git(["push", "-q", "origin", "main"], in: repo)
        _ = try git(["branch", "feat"], in: repo)
        _ = try git(["push", "-q", "origin", "feat"], in: repo)
        _ = try git(["branch", "-D", "feat"], in: repo)
        return repo
    }

    private func installHook(_ body: String, in repo: URL) throws {
        let hooks = repo.appendingPathComponent(".git/hooks")
        try body.write(to: hooks.appendingPathComponent("post-checkout"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appendingPathComponent("post-checkout").path)
    }

    /// A hook that detaches the new checkout fails verification with everything left in place,
    /// including files a concurrent writer placed there mid-flight.
    @Test func verificationFailureLeavesLocalCheckoutInPlace() throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let tip = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["branch", "feat", tip], in: repo)
        let dest = GitWorktree.destination(repo: repo.path, branch: "feat")
        // Detach by rewriting the new worktree's HEAD file: running git inside the new
        // checkout from its own post-checkout hook deadlocks on the outer add's locks.
        try installHook("""
            #!/bin/sh
            for d in "\(repo.path)"/.git/worktrees/*/; do [ -d "$d" ] || continue; echo "\(tip)" > "$d/HEAD"; done
            echo precious > "\(dest)/precious.txt"
            exit 0
            """, in: repo)
        let failure = #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.addExisting(repo: repo.path, branch: "feat")
        }
        #expect(failure?.message.contains("left in place") == true)
        #expect(FileManager.default.fileExists(atPath: dest), "the checkout is left in place")
        #expect(FileManager.default.fileExists(atPath: dest + "/precious.txt"), "concurrent writes survive")
        #expect(try git(["rev-parse", "refs/heads/feat"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == tip)
        #expect(try git(["worktree", "list", "--porcelain"], in: repo).contains(dest))
    }

    /// A hook that replaces the fresh tracking branch plus breaks attachment must not lose
    /// the replacement: verification fails loudly and the foreign branch survives.
    @Test func remoteVerificationFailureNeverDeletesAReplantedBranch() throws {
        let repo = try makeRepoWithOrigin()
        defer { try? FileManager.default.removeItem(at: repo) }
        let tip = try git(["rev-parse", "refs/remotes/origin/feat"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let dest = GitWorktree.destination(repo: repo.path, branch: "feat")
        try installHook("""
            #!/bin/sh
            rm -rf "\(repo.path)"/.git/worktrees/*
            /usr/bin/git -C "\(repo.path)" branch -m feat stash
            /usr/bin/git -C "\(repo.path)" branch feat \(tip)
            echo precious > "\(dest)/precious.txt"
            exit 0
            """, in: repo)
        let failure = #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.addExisting(repo: repo.path, branch: "origin/feat")
        }
        #expect(failure?.message.contains("left in place") == true)
        #expect(FileManager.default.fileExists(atPath: dest), "the checkout is left in place")
        #expect(FileManager.default.fileExists(atPath: dest + "/precious.txt"), "concurrent writes survive")
        #expect(try git(["rev-parse", "refs/heads/feat"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines) == tip,
                "the replacement branch survives")
    }
}
