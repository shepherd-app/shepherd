import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite(.integrationTimeLimit)
struct ParallelCheckoutTests {
    /// Past git's threshold for writing files side by side (100), a new worktree still has every file, as committed.
    @Test func aLargeWorktreeIsWholeAndClean() throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<150).map { ("dir\($0 % 7)/file\($0).txt", "contents \($0)\n") })
        let repo = try makeScratchRepo(files: files)
        #expect(GitWorktree.parallelCheckout(repo: repo.path).first == "-c")
        let path = try GitWorktree.add(repo: repo.path, branch: "agent/large")
        let worktree = URL(fileURLWithPath: path)
        #expect(try git(["status", "--porcelain"], in: worktree).isEmpty)
        for (name, contents) in files {
            #expect(try String(contentsOf: worktree.appendingPathComponent(name), encoding: .utf8) == contents)
        }
    }

    @Test func thePersonsOwnSettingStands() throws {
        let repo = try makeScratchRepo()
        try git(["config", "checkout.workers", "1"], in: repo)
        #expect(GitWorktree.parallelCheckout(repo: repo.path).isEmpty)
    }
}
