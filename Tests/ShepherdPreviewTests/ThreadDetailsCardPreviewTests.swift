import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The thread details card (ThreadDetailsCard board) docked beside a real thread: where it runs, its branch with a pull
/// request whose checks run, then its subagents, which no longer dock above the composer. Running (one waiting on its
/// parent), all done, a thread outside git with subagents only, and folded in a narrow thread. Light and dark.
@Suite("Thread details card previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL) to render previews"))
@MainActor
struct ThreadDetailsCardPreviewTests {
    @Test func theCardListsTheThreadsSubagents() async throws {
        let now = Date()
        let card = BranchCardModel(space: "Shepherd", branch: "agent/native-restyle", worktree: true, directory: "/tmp/native-restyle", others: [])
        let pull = PullRequestSummary(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shepherd", number: 418), title: "Restyle native UI",
                                      author: "baily", updatedAt: now, state: .open, checks: .running, headRef: card.branch, baseRef: "main")
        let status = BranchCardStatus(git: BranchCardGit(additions: 190, deletions: 58, base: "main", behind: 3, ahead: 1), pull: pull)
        let git = BranchCardStore(handle: BranchCardHandle(agentID: AgentID(), card: { card }, load: { _ in status }, perform: { _ in }))
        await git.refresh()

        let cases: [(String, [ChildRun], Bool, BranchCardStore?, CGFloat)] = [
            ("running", Array(Threads.liveRuns.prefix(3)), true, git, 1440),
            ("done", Threads.doneRuns, false, git, 1440),
            ("no-git", Array(Threads.liveRuns.prefix(3)), true, nil, 1440),
            ("folded", Array(Threads.liveRuns.prefix(3)), true, git, 900),
        ]
        for (name, runs, running, store, width) in cases {
            let fixture = ThreadFixture(Threads.subagents(runs, running: running))
            defer { fixture.store.stop() }
            try await Preview.render("thread-details-\(name)", size: CGSize(width: width, height: 760),
                                     ready: { fixture.store.ready && fixture.store.hasTray }) {
                fixture.thread(title: "Restyle native UI")
                    .modifier(BranchCardDock(store: store, branch: store == nil ? nil : card.branch, active: true,
                                             subagents: ThreadDetailsSubagents(store: fixture.store, inspect: { _ in }, steer: nil),
                                             location: ThreadDetailsLocation(mac: "This Mac", directory: "/tmp/native-restyle")))
                    .environment(\.threadDetailsOpener, .preview)
            }
        }
    }
}
