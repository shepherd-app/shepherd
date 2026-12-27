import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Changes on the base branch and off it (BaseSyncPhoneScene, BaseSyncPadScene, BaseSyncDuoOpenScene): the same routes on every
// device, a pushed list on the phone and the side pane's on iPad and the open Duo.
extension FixtureCatalog {
    static var baseSync: [FixtureScreen] {
        let ref = FixtureData.ref(FixtureData.preview)
        return BaseSyncFixture.State.allCases.map { state in
            FixtureScreen(name: "base-sync-\(state.rawValue)", hosts: BaseSyncFixture.hosts(state),
                          routes: [.thread(ref), .review(.changes(ref, file: nil))], prepare: { app in
                let store = ChangesFixture.store
                await ReviewFixture.loaded(store)
                await ReviewFixture.until { BranchStatusStore.of(ref).status != nil }
                if state == .compare {
                    store.pickBase("origin/master")
                    await ReviewFixture.until { store.list?.scope == .branch(base: "origin/master") && !store.loading }
                }
                if state == .pick {
                    app.navigator.reviewPresentation.state(for: ref).pickingBase = true
                    await ReviewFixture.until { store.branches != nil }
                }
            }, verify: { _ in
                let problem = BaseSyncFixture.problem(state, store: ChangesFixture.store, status: BranchStatusStore.of(ref).status)
                FixtureCheck.report(problem.map { "FIXTURE CHECK FAILED: \($0)" } ?? "FIXTURE CHECK ok: \(state.rawValue) compares what it says")
            })
        }
    }
}

enum BaseSyncFixture {
    enum State: String, CaseIterable, Sendable {
        case clean, dirty, compare, pick, behind, diverged, gone, feature, missing

        var onBase: Bool { self != .feature && self != .missing }
        var branch: String { onBase ? "nightly" : ChangesFixture.branch }
    }

    static let base = "origin/nightly"

    static func hosts(_ state: State) -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        if let index = hosts[0].state.agents.firstIndex(where: { $0.id == FixtureData.preview }) {
            hosts[0].state.agents[index].name = state.onBase ? "Tidy refund copy" : "Add refund events"
            hosts[0].state.agents[index].worktreeBranch = state.onBase ? nil : state.branch
            hosts[0].state.agents[index].worktreeBase = base
            hosts[0].state.agents[index].checkout = AgentCheckout(branch: state.branch, changedFiles: 2)
        }
        hosts[0].threads[FixtureData.preview] = ChangesFixture.thread()
        let clean = state == .clean || state == .behind || state == .diverged
        let repo = ChangesFixture.Repo(files: clean ? [] : ChangesFixture.files, branch: state.branch, base: base, baseName: "nightly",
                                       mergeBase: "3f2a91c", lastTurn: nil, turnFiles: [])
        let changes = ChangesFixture.reply(repo)
        var overview = ChangesFixture.overview(repo)
        if state.onBase {
            // The release pull request open from nightly is not this branch's review: the host leaves it out.
            overview.defaultScope = .uncommitted
            overview.pullRequest = nil
        }
        if clean { overview.entries = overview.entries.filter { $0.scope != .uncommitted } + [.init(scope: .uncommitted, files: 0, added: 0, removed: 0)] }
        if state == .missing {
            overview.defaultScope = .uncommitted
            overview.defaultBase = nil
        }
        let (read, status) = (overview, status(state))
        hosts[0].reply = { request in
            guard case .agentQuery(let id, let agentID, let query) = request, agentID == FixtureData.preview else { return nil }
            switch query {
            case .changesOverview: return .agentResult(id: id, result: .changesOverview(read))
            case .changesList(scope: .branch(base: nil), _, _) where state == .missing:
                return .error(id: id, code: ChangesError.gitFailed, message: "No base branch to compare with.")
            case .branchStatus: return .agentResult(id: id, result: .branchStatus(status))
            default: return changes(request)
            }
        }
        return hosts
    }

    static func status(_ state: State) -> RemoteBranchStatus {
        let upstream = "refs/remotes/origin/\(state.branch)"
        let sync = switch state {
        case .behind: BranchSyncStatus(branch: state.branch, head: "a", upstream: upstream, tip: "b", ahead: 0, behind: 4, readOnlyReason: nil)
        case .diverged: BranchSyncStatus(branch: state.branch, head: "a", upstream: upstream, tip: "b", ahead: 2, behind: 3, readOnlyReason: nil)
        case .gone: BranchSyncStatus(branch: state.branch, head: "a", upstream: upstream, tip: nil, ahead: nil, behind: nil, readOnlyReason: "Upstream is missing.")
        case .feature: BranchSyncStatus(branch: state.branch, head: "a", upstream: upstream, tip: "b", ahead: 2, behind: 0, readOnlyReason: nil)
        case .clean, .dirty, .compare, .pick, .missing: BranchSyncStatus(branch: state.branch, head: "a", upstream: upstream, tip: "a", ahead: 0, behind: 0, readOnlyReason: nil)
        }
        let pull = PullRequestSummary(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/payments", number: 31), title: "Add refund events",
                                      author: "mara", updatedAt: Date(timeIntervalSince1970: FixtureData.start / 1000), state: .open,
                                      checks: .passed, reviewDecision: nil, headRef: ChangesFixture.branch, baseRef: "nightly",
                                      additions: 200, deletions: 8)
        return RemoteBranchStatus(base: state == .missing ? nil : "nightly", behind: state == .feature ? 3 : 0, additions: 33, deletions: 11,
                                  pull: state == .feature ? pull : nil, sync: sync)
    }

    /// What the screen must not get wrong whatever it looks like.
    @MainActor static func problem(_ state: State, store: ReviewStore, status: RemoteBranchStatus?) -> String? {
        if state.onBase, status?.pull != nil || store.scopeOptions.contains(where: { $0.kind == .pullRequest }) { return "the base branch offers a pull request" }
        if state == .pick, let branches = store.branches, changesPullRequestBase(branches, branch: store.overview?.branch) != nil {
            return "the base branch's picker offers a pull request's base"
        }
        if (store.comparedBase != nil) != (state == .compare || !state.onBase) { return "the picker checks \(store.comparedBase ?? "nothing")" }
        let expected: ChangesScope = switch state {
        case .compare: .branch(base: "origin/master")
        case .feature, .missing: .branch(base: nil)
        default: .uncommitted
        }
        if store.scope != expected { return "compares \(String(describing: store.scope)), not \(expected)" }
        if (store.missingBase != nil) != (state == .missing) { return "missing base: \(store.missingBase ?? "none")" }
        if state == .missing, store.loadError != nil || !store.entries.isEmpty { return "a missing base shows a failure or files" }
        if (store.comparisonReset != nil) != (state == .compare) { return "the way back is wrong" }
        if store.canCommit != ![.compare, .missing, .clean, .behind, .diverged].contains(state) { return "Commit is wrong" }
        return nil
    }
}
