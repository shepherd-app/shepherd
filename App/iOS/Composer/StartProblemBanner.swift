import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote

/// The thread's Can't start banner above the composer, the Mac's (`Composer`): why the agent's pi
/// stopped, then the buttons `NativeStartBanner` names, or progress while a Retry is under way. It draws the
/// presentation it is given (the problem, the store's restart state, the host's capability and connection, all
/// folded in `NativeStartBanner`) and reports a tap; the thread's store owns the progress and the refusal.
struct StartProblemBanner: View, Equatable {
    let banner: NativeStartBanner
    let perform: (NativeStartAction) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.banner == rhs.banner }

    var body: some View {
        SHBanner(banner.inProgress ? .running : .failed, title: banner.title, message: banner.message.isEmpty ? nil : banner.message,
                 stacked: !banner.actions.isEmpty) {
            ForEach(banner.actions, id: \.self) { action in
                Button(action.title) { perform(action) }
                    .buttonStyle(.sh(action == .startNewConversation ? .ghost : .secondary))
            }
        }
    }
}

/// Where the first reply would stand while the agent starts for its first message, and when it couldn't (HarnessReadyTouch): a quiet
/// line, then the card with why, what to do and Retry. Nothing here sends by itself. A stop whose host names no cause has the
/// composer's banner instead.
struct ThreadStartSection: View {
    let store: NativeThreadStore
    let ref: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let host = hosts.host(ref.host), engine = hosts.agent(ref)?.engine ?? .pi
        let name = host?.name ?? "the host"
        if let banner = Self.card(store, host: host, engine: engine) {
            SHStartProblemCard(title: banner.title, message: banner.message, details: banner.details,
                               actions: banner.actions.map { action in .init(action.title) { perform(action, host: host) } })
        } else if store.stopsStart || (store.startProblem?.cause != nil && store.startRestart != nil) {
            Text(NativeStartBanner.starting(engine, host: name))
                .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func card(_ store: NativeThreadStore, host: MobileHost?, engine: AgentEngine) -> NativeStartBanner? {
        guard store.startProblem?.cause != nil,
              let banner = NativeStartBanner(store: store, offered: offered(host), connected: host?.connectedClient != nil,
                                             host: host?.name ?? "the host", engine: engine), !banner.inProgress else { return nil }
        return banner
    }

    static func offered(_ host: MobileHost?) -> Bool { host.map { NativeStartRestart.isOffered(by: $0.capabilities) } ?? false }

    private func perform(_ action: NativeStartAction, host: MobileHost?) {
        switch action {
        case .signIn(let engine, _), .turnOn(let engine), .install(let engine):
            navigator.open(.settings(SettingsPage.harness(engine).route(host: ref.host)))
        case .chooseModel:
            navigator.composerPresentation.state(for: ref).choosingModel = true
        case .retry, .startNewConversation:
            guard let client = host?.connectedClient else { return }
            let store = store, agent = ref.agent, offered = Self.offered(host)
            Task {
                await NativeStartRestart.perform(action, store: store, offered: offered, connected: true) {
                    try await client.agentAction(agentID: agent, action: $0)
                }
            }
        case .locateFolder: break
        }
    }
}
