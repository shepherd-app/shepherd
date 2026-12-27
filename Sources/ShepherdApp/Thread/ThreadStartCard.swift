import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// What a thread's Couldn't start card can do, and the Mac it names ("this Mac", "Studio").
struct ThreadStartActions: Equatable {
    var host: String
    /// This Mac's own app can install a harness for it.
    var installs: Bool
    var perform: (NativeStartAction) -> Void
    /// Stages a choice for Retry, as a picker lists it.
    var useModel: (String) -> Void

    static func == (a: Self, b: Self) -> Bool { a.host == b.host && a.installs == b.installs }
}

extension EnvironmentValues {
    /// Set for an agent's own thread; elsewhere the composer's banner says why it stopped.
    @Entry var threadStartActions: ThreadStartActions? = nil
}

/// Where the first reply would stand while the agent starts for its first message, and when it couldn't (HarnessReadyMac): a quiet
/// line, then the card with why, what to do and Retry. Nothing here sends by itself.
struct ThreadStartSection: View {
    let store: NativeThreadStore
    @Environment(\.threadStartActions) private var actions
    @Environment(\.threadHarness) private var harness
    @Environment(\.threadModelHostID) private var hostID
    @Environment(\.threadModelListing) private var remoteListing
    @Environment(\.modelPickerContext) private var context
    @State private var picker = HarnessPickerState()
    @State private var choosing = false

    var body: some View {
        if let actions {
            if let problem = store.startProblem, let cause = problem.cause, let said = problem.explained(host: actions.host) {
                SHStartProblemCard(
                    title: said.title, message: said.message, source: store.stagedStartModel ?? cause.source(thinking: store.thinking, host: actions.host),
                    details: problem.causeDetails,
                    actions: problem.actions(canRestart: true, canLocateFolder: true, installs: actions.installs).map { action in
                        .init(action.title) { if action == .chooseModel { choose(cause) } else { actions.perform(action) } }
                    })
                    .popover(isPresented: $choosing, arrowEdge: .bottom) { models(cause, actions) }
            } else if store.stopsStart {
                Text(NativeStartBanner.starting(harness, host: actions.host))
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
            }
        }
    }

    private func choose(_ cause: NativeStartCause) {
        picker.open(context?.known(hostID).map { HarnessModelPicker(listing: $0.forNewThreads) },
                    recent: RecentModels.load().map(\.id), current: store.stagedStartModel ?? cause.listedModel)
        choosing = true
    }

    private func models(_ cause: NativeStartCause, _ actions: ThreadStartActions) -> some View {
        HarnessPicker(state: picker, thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                      choose: { id in
                          choosing = false
                          actions.useModel(id)
                      }, chooseThinking: { _ in }, chooseSpeed: { _ in }, openSettings: {
                          choosing = false
                          context?.openSettings($0, hostID)
                      }, close: { choosing = false }, retry: {
                          await context?.retryFailed(hostID)
                          await load(cause)
                      })
            .task { await load(cause) }
    }

    private func load(_ cause: NativeStartCause) async {
        let listing = if let remoteListing { await remoteListing() } else { await context?.listing() }
        guard let listing, !Task.isCancelled else { return }
        picker.update(HarnessModelPicker(listing: listing.forNewThreads), current: store.stagedStartModel ?? cause.listedModel)
    }
}
