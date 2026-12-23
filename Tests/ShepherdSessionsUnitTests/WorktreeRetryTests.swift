import Testing
@testable import ShepherdSessions

/// git dies when it reads another worktree's record while that one is being written.
@Suite struct WorktreeRetryTests {
    static let race = GitWorktree.Failure(message: "Preparing worktree (new branch 'b')\nfatal: failed to read .git/worktrees/other/commondir: Undefined error: 0")

    @Test func aHalfWrittenSiblingIsTriedAgainAfterCleaningUp() throws {
        var tries = 0, cleaned = 0
        try GitWorktree.retryingUnreadableSibling {
            tries += 1
            if tries < 3 { throw Self.race }
        } cleanup: { cleaned += 1 }
        #expect(tries == 3 && cleaned == 2)
    }

    @Test func anyOtherFailureStandsAndTouchesNothing() {
        var tries = 0, cleaned = 0
        #expect(throws: GitWorktree.Failure.self) {
            try GitWorktree.retryingUnreadableSibling {
                tries += 1
                throw GitWorktree.Failure(message: "fatal: a branch named 'b' already exists")
            } cleanup: { cleaned += 1 }
        }
        #expect(tries == 1 && cleaned == 0, "a branch someone else made is never deleted")
    }
}
