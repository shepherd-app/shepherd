import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A thread's side chat (`/btw`, `Agent.sideChatOf`) on iPhone, iPad and iPhone Duo: a read-only fork of the thread's conversation
/// that its host runs, as the Mac's Side chat tab shows it. On regular width it is the side pane's Side chat tab; on a phone (and a
/// half-open or laptop-posed Duo) a sheet over the thread (`MobileNavigator.open`). It lives only while it is open: End, hiding the pane on it or
/// dismissing its sheet deletes it on its host, and nothing brings it back.
@MainActor
enum SideChats {
    /// The side chat of `thread` its host has: its newest.
    static func of(_ thread: AgentRef, hosts: MobileHosts) -> AgentRef? {
        hosts.host(thread.host)?.state.agents.last { $0.sideChatOf == thread.agent }.map { AgentRef(host: thread.host, agent: $0.id) }
    }

    /// `/btw <question>` sent from `thread`'s composer: its host forks the thread and asks the side chat `question`, then this window
    /// shows the side chat. Throws what the host (or a host too old for it, without asking) said.
    static func start(_ thread: AgentRef, question: String, hosts: MobileHosts, navigator: MobileNavigator) async throws {
        let earlier = of(thread, hosts: hosts)
        try await AgentActions.startSideChat(thread, question: question, hosts: hosts)
        // The host pushes the side chat as it adds it, and answers once its pi starts: the push is usually here first.
        for _ in 0..<100 {
            if let now = of(thread, hosts: hosts), now != earlier { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        navigator.open(.sidePane(.sideChat(thread)))
    }

    /// Any close of `thread`'s side chat: its host deletes it. A failure (the host offline) is shown; the side chat stays until a
    /// later close reaches the host.
    static func end(_ thread: AgentRef, hosts: MobileHosts, navigator: MobileNavigator) {
        guard let sideChat = of(thread, hosts: hosts) else { return }
        AgentActions.run("Couldn’t end the side chat", navigator: navigator) {
            try await AgentActions.delete(sideChat, hosts: hosts)
        }
    }
}

/// The side chat of `thread`: a head saying it is a read-only fork, with End, over its own transcript and composer. The pane's tab
/// and the phone's sheet draw this.
struct SideChatPane: View {
    let thread: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if let sideChat = SideChats.of(thread, hosts: hosts) {
            VStack(spacing: 0) {
                SideChatHead {
                    // The sheet's dismissal and the pane's tab both end it (`MobileNavigator.closedSideChat`).
                    if navigator.presented?.route == .sidePane(.sideChat(thread)) {
                        navigator.dismissPresented()
                    } else {
                        SideChats.end(thread, hosts: hosts, navigator: navigator)
                        navigator.sidePane.tab = .changes
                    }
                }
                SideChatThread(ref: sideChat)
            }
            .id(sideChat)
        } else {
            SHEmptyState(Text("No side chat"), message: "Ask one with /btw and a question in the thread.", showsMark: false) { EmptyView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The head: "Read-only" in a quiet pill, what it is, and End (the Mac's `SideChatHead`).
private struct SideChatHead: View {
    let end: () -> Void

    var body: some View {
        HStack(spacing: SH.Space.m) {
            Text("Read-only")
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(Color.sh.textPrimary)
                .padding(.horizontal, SH.Space.m)
                .padding(.vertical, SH.Space.xxs)
                .background(Color.sh.bgSelected, in: Capsule())
            Text("A fork of this thread")
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
            Spacer(minLength: SH.Space.m)
            Button("End", action: end)
                .buttonStyle(.sh(.ghost))
                .accessibilityHint("Ends the side chat and deletes it")
        }
        .padding(.horizontal, MobileLayout.gutter)
        .frame(minHeight: SH.Height.touch)
        .overlay(alignment: .bottom) { SHHairline() }
        .accessibilityElement(children: .contain)
    }
}

/// The side chat's own thread: its transcript and a composer (no `/btw` of its own), polled while on screen.
private struct SideChatThread: View {
    let ref: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(ThreadStores.self) private var threads

    var body: some View {
        let host = hosts.host(ref.host)
        let store = threads.store(for: ref)
        ThreadTranscript(ref: ref, store: store, banner: banner(host: host, store: store))
            .safeAreaInset(edge: .bottom, spacing: 0) { ThreadComposer(ref: ref) }
            .background(Color.sh.bgWindow)
            // The design chat's poll loop is any agent's: its thread, through its viewers, while on screen.
            .designAgentThread(ref)
    }

    private func banner(host: MobileHost?, store: NativeThreadStore) -> String? {
        guard let host else { return "This host was forgotten." }
        if !host.phase.isConnected { return "\(host.name) is offline · showing the last known side chat" }
        return store.loadError
    }
}
