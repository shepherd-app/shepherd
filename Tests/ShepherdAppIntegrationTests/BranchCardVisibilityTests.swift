import ShepherdCore
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// The branch card reads git and GitHub only while the main window can be seen: each read is
/// several processes, and nobody sees what a covered, minimized or hidden window's card says.
@Suite("Branch card visibility", .mainActorExclusive)
@MainActor
struct BranchCardVisibilityTests {
    /// Whether the window can be seen, as `MainWindowRoutes` publishes it.
    @Observable final class Presence {
        var visible: Bool
        init(visible: Bool) { self.visible = visible }
    }

    /// A card whose reads are counted.
    @MainActor private final class CountedCard {
        private(set) var loads = 0
        private(set) var store: BranchCardStore!

        init() {
            let card = BranchCardModel(space: "payments", branch: "agent/refunds", worktree: false, directory: nil, others: [])
            store = BranchCardStore(handle: BranchCardHandle(agentID: AgentID(), card: { card }, load: { [weak self] _ in
                self?.loads += 1
                return BranchCardStatus(git: BranchCardGit())
            }, perform: { _ in }))
        }
    }

    /// The card under test, and a witness whose window is always seen: once the witness has read,
    /// a read the other card was going to make for the same change has run too.
    private struct Cards: View {
        let card: BranchCardStore
        let witness: BranchCardStore
        let presence: Presence

        var body: some View {
            VStack(spacing: 0) {
                dock(card).environment(\.mainWindowVisible, presence.visible)
                dock(witness)
            }
        }

        private func dock(_ store: BranchCardStore) -> some View {
            Color.clear.modifier(BranchCardDock(store: store, branch: "agent/refunds", active: true))
        }
    }

    @Test func aCardNobodyCanSeeReadsNothingUntilItsWindowShows() async throws {
        let card = CountedCard(), witness = CountedCard()
        let presence = Presence(visible: false)
        let window = OffscreenWindow(size: CGSize(width: 900, height: 600),
                                     Cards(card: card.store, witness: witness.store, presence: presence))
        defer { window.close() }
        func witnessReads(_ count: Int) async throws {
            try await eventuallyOnMain("the witness's read \(count)") {
                ListPerf.settle(window)
                return witness.loads == count
            }
        }
        /// Asks both cards to read again, twice in a row, each time until the witness has.
        func askBoth() async throws {
            for _ in 0..<2 {
                let next = witness.loads + 1
                card.store.requestRefresh()
                witness.store.requestRefresh()
                try await witnessReads(next)
            }
        }

        try await witnessReads(1)
        #expect(card.loads == 0, "it read as it mounted in a window nobody can see")
        try await askBoth()
        #expect(card.loads == 0, "it read when asked to in a window nobody can see")

        for shown in 1...2 {
            presence.visible = true
            try await eventuallyOnMain("the shown card's read") {
                ListPerf.settle(window)
                return card.loads >= shown
            }
            // Time for a second read to show itself.
            witness.store.requestRefresh()
            try await witnessReads(witness.loads + 1)
            #expect(card.loads == shown, "showing the window reads once")

            presence.visible = false
            ListPerf.settle(window)
            try await askBoth()
            #expect(card.loads == shown, "it read after its window was hidden again")
        }
    }
}
