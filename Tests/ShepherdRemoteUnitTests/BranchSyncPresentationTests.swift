import ShepherdProtocol
import ShepherdRemote
import Testing

@Suite("Branch sync presentation")
struct BranchSyncPresentationTests {
    private static func status(ahead: Int?, behind: Int?, upstream: String? = "refs/remotes/origin/nightly") -> BranchSyncStatus {
        BranchSyncStatus(branch: "nightly", upstream: upstream, ahead: ahead, behind: behind)
    }

    @Test func eachStateOffersItsOneAction() {
        let cases: [(BranchSyncStatus, String, BranchSyncPresentation.Action?)] = [
            (Self.status(ahead: 0, behind: 0), "Up to date with origin/nightly", nil),
            (Self.status(ahead: 0, behind: 4), "4 commits to pull from origin/nightly", .pull),
            (Self.status(ahead: 1, behind: 0), "1 commit to push", .push),
            (Self.status(ahead: 2, behind: 3), "2 commits to push, 3 to pull", .sync),
            (Self.status(ahead: nil, behind: nil), "origin/nightly is gone", .fix),
        ]
        for (status, label, action) in cases {
            let row = BranchSyncPresentation(status)
            #expect(row.label == label && row.action == action && row.note == nil)
        }
    }

    /// No upstream is not proof the branch is new: origin's branch of that name is never adopted.
    @Test func anUnprovenBranchIsNotOfferedForPublishing() {
        let row = BranchSyncPresentation(Self.status(ahead: nil, behind: nil, upstream: nil))
        #expect(row.label == "No upstream" && row.action == nil && row.note != nil)
    }

    /// A new empty file has no lines to count, and an older host leaves new files out of its counts.
    @Test func newFilesAreNeverCalledClean() {
        #expect(BranchChangesRow(additions: 0, deletions: 0, changedFiles: 1) == .files("1 uncommitted file"))
        #expect(BranchChangesRow(additions: 0, deletions: 0, changedFiles: 0) == .none)
        #expect(BranchChangesRow(additions: 3, deletions: 0, changedFiles: 0) == .lines)
    }

    private static func overview(branch: String, base: String?, scope: ChangesScope) -> ChangesOverview {
        ChangesOverview(repository: "/r", branch: branch, defaultScope: scope, defaultBase: base,
                        entries: [.init(scope: .uncommitted, files: 3), .init(scope: .pullRequest, unavailable: "No pull request for this branch.")])
    }

    @Test func theBaseBranchHasNoPullRequestScope() {
        let base = Self.overview(branch: "nightly", base: "origin/nightly", scope: .uncommitted)
        #expect(!changesScopeOptions(base, selected: .uncommitted, base: nil).contains { $0.kind == .pullRequest })
        var feature = Self.overview(branch: "agent/x", base: "origin/nightly", scope: .branch(base: nil))
        feature.pullRequest = ChangesPullRequest(number: 31, title: "Add refund events", isDraft: false, state: "OPEN",
                                                base: "nightly", head: "agent/x", url: "https://example.test/pr/31")
        #expect(changesScopeOptions(feature, selected: .uncommitted, base: nil).contains { $0.kind == .pullRequest })
    }

    @Test func theBaseBranchsPickerHasNoPullRequestBase() {
        let branches = ChangesBranches(defaultBase: "origin/nightly", pullRequestBase: "origin/master", branches: [])
        #expect(changesPullRequestBase(branches, branch: "nightly") == nil)
        #expect(changesPullRequestBase(branches, branch: "agent/x") == "origin/master")
    }

    @Test func aPickedComparisonGoesBackToWhatTheBranchOpensOn() {
        let base = Self.overview(branch: "nightly", base: "origin/nightly", scope: .uncommitted)
        let review = changesComparisonReset(.branch(base: "origin/master"), overview: base, preference: "origin/nightly")
        #expect(review == ChangesComparisonReset(title: "Back to uncommitted", scope: .uncommitted, onBase: true))
        #expect(changesComparisonReset(.uncommitted, overview: base, preference: nil) == nil)
        #expect(changesUncommittedNote(base) == "includes 3 uncommitted files")

        let feature = Self.overview(branch: "agent/x", base: "origin/nightly", scope: .branch(base: nil))
        #expect(changesComparisonReset(.branch(base: "origin/master"), overview: feature, preference: nil)?.scope == .branch(base: nil))
        #expect(changesComparisonReset(.branch(base: nil), overview: feature, preference: nil) == nil)
        #expect(changesComparisonReset(.branch(base: "origin/nightly"), overview: feature, preference: nil) == nil)
    }

    @Test func aPickedDefaultInAnotherSpellingShowsNoWayBack() {
        let feature = Self.overview(branch: "agent/x", base: "origin/nightly", scope: .branch(base: nil))
        // The picker carries full refs where the engine answers shorthand: the same base either way.
        #expect(changesComparisonReset(.branch(base: "refs/remotes/origin/nightly"), overview: feature, preference: nil) == nil)
        #expect(changesComparisonReset(.branch(base: "origin/nightly"), overview: feature, preference: nil) == nil)
        let localDefault = Self.overview(branch: "agent/x", base: "main", scope: .branch(base: nil))
        #expect(changesComparisonReset(.branch(base: "refs/heads/main"), overview: localDefault, preference: nil) == nil)
        // Genuinely different refs still offer the way back.
        let reset = changesComparisonReset(.branch(base: "refs/remotes/origin/master"), overview: feature, preference: nil)
        #expect(reset == ChangesComparisonReset(title: "Back to origin/nightly", scope: .branch(base: nil), onBase: false))
        let local = changesComparisonReset(.branch(base: "refs/heads/nightly"), overview: feature, preference: nil)
        #expect(local == ChangesComparisonReset(title: "Back to origin/nightly", scope: .branch(base: nil), onBase: false))
        // A local branch literally named "origin/nightly" is not origin's nightly.
        let collision = changesComparisonReset(.branch(base: "refs/heads/origin/nightly"), overview: feature, preference: nil)
        #expect(collision == ChangesComparisonReset(title: "Back to origin/nightly", scope: .branch(base: nil), onBase: false))
    }

    @Test func aFeatureWithoutItsBaseSaysSoRatherThanShowingUncommitted() {
        let missing = Self.overview(branch: "agent/x", base: nil, scope: .uncommitted)
        #expect(changesMissingBase(missing, preference: "origin/nightly") == "origin/nightly")
        #expect(changesDefaultScope(missing, preference: "origin/nightly") == .branch(base: nil))
        // No preference, or the base branch itself without an origin: its uncommitted files are what there is.
        #expect(changesDefaultScope(missing, preference: nil) == .uncommitted)
        let local = Self.overview(branch: "nightly", base: nil, scope: .uncommitted)
        #expect(changesMissingBase(local, preference: "origin/nightly") == nil)
    }
}
