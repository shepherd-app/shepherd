import Foundation
import Testing
@testable import ShepherdSessions

@Suite struct AutomaticCloseTests {
    typealias Close = GitWorktree.AutomaticClose

    @Test func orchestratorCleanupToleratesOnlyIgnoredBuildOutputs() {
        // `.build/` from the run's own `swift test`: present at capture, unchanged since.
        #expect(Close.cleanlinessBlocker(status: "", capturedIgnored: ".build/\0", currentIgnored: ".build/\0", policy: .orchestrator) == nil)
        // A tracked edit still blocks.
        #expect(Close.cleanlinessBlocker(status: " M README.md", capturedIgnored: ".build/\0", currentIgnored: ".build/\0", policy: .orchestrator) != nil)
        // An unignored untracked file still blocks.
        #expect(Close.cleanlinessBlocker(status: "?? notes.txt", capturedIgnored: "", currentIgnored: "", policy: .orchestrator) != nil)
        // An ignored file that arrived after the safety check still blocks.
        #expect(Close.cleanlinessBlocker(status: "", capturedIgnored: "", currentIgnored: "ignored.txt\0", policy: .orchestrator) != nil)
        // So does one that went missing.
        #expect(Close.cleanlinessBlocker(status: "", capturedIgnored: "ignored.txt\0", currentIgnored: "", policy: .orchestrator) != nil)
    }

    @Test func mergedPullRequestCleanupStillRefusesAnyIgnoredFiles() {
        #expect(Close.cleanlinessBlocker(status: "", capturedIgnored: "", currentIgnored: "", policy: .mergedPullRequest) == nil)
        #expect(Close.cleanlinessBlocker(status: "", capturedIgnored: ".build/\0", currentIgnored: ".build/\0", policy: .mergedPullRequest) != nil)
    }
}
