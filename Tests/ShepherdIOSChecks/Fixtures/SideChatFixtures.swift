import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// `/btw` on iPhone, iPad and iPhone Duo: a side question sent from a thread's composer goes to the thread's host as a side chat
// (`RemoteAgentAction.startSideChat`), never to the thread, and shows where the window shows the side pane (a sheet on a phone, the
// pane's Side chat tab on regular width). Closing it, however, deletes it on the host for good; a host too old for it is asked
// nothing and the reason is shown. The host keeps its agents and answers as Shepherd's does; any other change fails the screen.
extension FixtureCatalog {
    static var sideChat: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        return [
            // Asked: the side chat shows, its question and answer in it; the thread is sent nothing.
            FixtureScreen(name: "btw", hosts: SideChatFixtures.hosts(), routes: [.thread(thread)],
                          prepare: { app in await SideChatFixtures.ask(app) }),
            // Closed (the sheet swiped down, the pane hidden on it): deleted on the host, with nothing left to open again.
            FixtureScreen(name: "btw-closed", hosts: SideChatFixtures.hosts(), routes: [.thread(thread)],
                          prepare: { app in await SideChatFixtures.ask(app); await SideChatFixtures.close(app) }),
            // End, pressed: the same.
            FixtureScreen(name: "btw-end", hosts: SideChatFixtures.hosts(), routes: [.thread(thread)],
                          prepare: { app in await SideChatFixtures.ask(app); await SideChatFixtures.end(app) }),
            // A host without `agent.sideChat.v1`: nothing is sent, the reason shows, and the draft comes back.
            FixtureScreen(name: "btw-old-host", hosts: SideChatFixtures.hosts(capable: false), routes: [.thread(thread)],
                          prepare: { app in await SideChatFixtures.refused(app) }),
        ]
    }
}

@MainActor enum SideChatFixtures {
    static let sideChat = AgentID(rawValue: "agent-side-chat")
    static let question = "why does the outbox lease rows?"
    static let answer = "So two workers never send the same row: a lease marks it taken for thirty seconds, renewed while the send runs."

    static func hosts(capable: Bool = true) -> [FixtureHostData] {
        var hosts = ThreadFixtures.hosts()
        let keep = Keep(state: hosts[0].state)
        hosts[0].threads[sideChat] = FixtureData.snapshot([
            FixtureData.user("s1", question, at: 1_000),
            FixtureData.assistant("s2", answer, at: 4_000),
        ])
        hosts[0].accepts = { request in keep.accept(request) }
        if !capable { hosts[0].capabilities = hosts[0].defaultCapabilities.filter { $0 != RemoteProtocol.sideChatCapability } }
        return hosts
    }

    /// The host's agents, changed as Shepherd's host changes them: a side chat added for `startSideChat`, deleted for its delete.
    final class Keep: @unchecked Sendable {
        private let lock = NSLock()
        private var state: ShepherdState

        init(state: ShepherdState) { self.state = state }

        func accept(_ request: RemoteRequest) -> RemoteReply? {
            guard case .agentAction(let id, let agentID, let action) = request else { return nil }
            let next: ShepherdState? = lock.withLock {
                switch action {
                case .startSideChat where agentID == FixtureData.preview:
                    var side = FixtureData.agent(sideChat, "Side chat", .done)
                    side.sideChatOf = agentID
                    state.agents.append(side)
                case .deleteKeepingWorktree where agentID == sideChat:
                    state.agents.removeAll { $0.id == sideChat }
                default:
                    return nil
                }
                return state
            }
            guard let next else { return nil }
            FixtureHost.running(FixtureData.studio)?.push(next)
            return .ok(id: id)
        }
    }

    private static var thread: AgentRef { FixtureData.ref(FixtureData.preview) }
    private static var host: FixtureHost? { FixtureHost.running(FixtureData.studio) }
    private static func check(_ ok: Bool, _ what: String) { TriggerFlowCheck.check(ok, what) }

    /// The side chat is where this window shows it: its sheet on a phone (or a half-open Duo), the pane's tab beside the thread.
    private static func showing(_ app: MobileApp) -> Bool {
        let navigator = app.navigator
        if navigator.presented?.route == .sidePane(.sideChat(thread)) { return true }
        return navigator.layout == .pad && navigator.sidePane.isOpen && navigator.sidePane.tab == .sideChat
    }

    /// Types `/btw …` in the thread's composer and presses Send, as a person does.
    private static func send(_ app: MobileApp) async {
        SidebarAutomationsCheck.enableAccessibility()
        let store = app.threads.store(for: thread)
        await FixtureCheck.wait("the thread to be ready", seconds: 12) { store.isLive && store.acceptsSend && !store.busy }
        store.draft = "/btw \(question)"
        // Send turns on once the composer has drawn the draft.
        await FixtureCheck.wait("Send to be on", seconds: 8) {
            TriggerFlowCheck.element("Send").map { !$0.accessibilityTraits.contains(.notEnabled) } == true
        }
        await TriggerFlowCheck.press("Send")
    }

    static func ask(_ app: MobileApp) async {
        let store = app.threads.store(for: thread)
        let before = store.snapshot?.messages.map(\.entryID)
        await send(app)
        await FixtureCheck.wait("the side chat to show", seconds: 12) { showing(app) }
        let asked = host?.accepted ?? []
        let started = asked.count == 1 && { if case .agentAction(_, FixtureData.preview, .startSideChat(question))? = asked.first { true } else { false } }()
        check(started, "/btw asks the thread's host for a side chat with the question: \(asked)")
        check(store.draft.isEmpty, "the composer empties")
        check(store.snapshot?.messages.map(\.entryID) == before && store.submissions.isEmpty, "the thread is sent nothing")
        check(SideChats.of(thread, hosts: app.hosts) == FixtureData.ref(sideChat), "the side chat is the host's")
        await FixtureCheck.wait("the side chat's answer to draw", seconds: 12) {
            app.threads.store(for: FixtureData.ref(sideChat)).snapshot?.messages.count == 2
        }
        // The side chat's own composer offers no `/btw` of its own (it is no thread of its own).
        check(TriggerFlowCheck.element("End") != nil, "the side chat shows End")
    }

    /// Closes it as a person does: swipes the sheet away on a phone, hides the pane on regular width.
    static func close(_ app: MobileApp) async {
        if app.navigator.presented != nil { app.navigator.presented = nil } else { app.navigator.sidePane.isOpen = false }
        await deleted(app)
    }

    static func end(_ app: MobileApp) async {
        await TriggerFlowCheck.press("End")
        await deleted(app)
    }

    private static func deleted(_ app: MobileApp) async {
        await FixtureCheck.wait("the host to delete the side chat", seconds: 12) { SideChats.of(thread, hosts: app.hosts) == nil }
        let asked = host?.accepted ?? []
        check(asked.count == 2 && asked.last.map { if case .agentAction(_, sideChat, .deleteKeepingWorktree) = $0 { true } else { false } } == true,
              "closing it deletes the side chat on its host: \(asked)")
        check(!showing(app), "nothing shows it")
        // Nothing brings it back: no tab, no row, and the route shows nothing of it.
        if app.navigator.layout == .pad { app.navigator.sidePane.show(.changes) }
        check(SideChats.of(thread, hosts: app.hosts) == nil, "no side chat is left to reopen")
    }

    static func refused(_ app: MobileApp) async {
        await send(app)
        await FixtureCheck.wait("the refusal to show", seconds: 8) {
            if case .search(.problem)? = app.navigator.presented?.route { true } else { false }
        }
        guard case .search(.problem(let title, let message))? = app.navigator.presented?.route else { return }
        check(title == "Couldn’t start a side chat" && message.contains("Update Shepherd on the Mac this thread runs on"),
              "an older host's refusal says to update it: \(title) · \(message)")
        check(host?.accepted.isEmpty == true && host?.requests.contains { $0.contains("agentAction") } == false, "the host is asked nothing")
        check(app.threads.store(for: thread).draft == "/btw \(question)", "the draft comes back")
        check(!showing(app), "no side chat shows")
    }
}
