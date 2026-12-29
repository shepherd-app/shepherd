import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A thread row's long-press menu in the sidebar and Home: the Mac's row menu for a connected host's thread (`RemoteRowMenu`
/// with Pin), each item only where the thread's own host takes it. Every action names the row's host and agent; nothing is
/// sent to any other host, and nothing reaches this device's files. Open in new window comes first where windows exist.
struct ThreadRowMenu: View {
    let thread: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        OpenInNewWindowButton(thread: thread)
        if let host = hosts.host(thread.host), let abilities = FleetThreadAbilities(thread: thread, hosts: hosts) {
            ThreadRowMenuItems(thread: thread, abilities: abilities, hostName: host.name)
        }
    }
}

extension FleetThreadAbilities {
    /// A listed thread's, on its own host; nil for one that host no longer lists.
    @MainActor init?(thread: AgentRef, hosts: MobileHosts) {
        guard let host = hosts.host(thread.host), let agent = host.agent(thread.agent) else { return nil }
        self.init(agent: agent, state: host.state, connected: host.phase.isConnected, capabilities: host.capabilities,
                  assignmentControlAllowed: host.canControlAssignments(lead: thread.agent))
    }
}

/// The items, from the thread's abilities. A host that is offline keeps only Unpin (a pin is this device's) and says why.
struct ThreadRowMenuItems: View {
    let thread: AgentRef
    let abilities: FleetThreadAbilities
    let hostName: String
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.mobileApp) private var app

    var body: some View {
        let sidebar = SidebarThreads.of(hosts)
        if let host = hosts.host(thread.host), let client = host.connectedClient, host.supports(RemoteProtocol.orchestratorsCapability),
           let orchestrator = host.agent(thread.agent)?.orchestrator, orchestrator.stopped || orchestrator.isBusy {
            let needsGrant = orchestrator.hasRemoteAssignments
            let allowed = !needsGrant || host.canControlAssignments(lead: thread.agent)
            Button(orchestrator.stopped ? "Resume work" : "Stop all work", systemImage: orchestrator.stopped ? "play" : "stop") {
                let (agent, stopping) = (thread.agent, !orchestrator.stopped)
                AgentActions.run("Couldn’t \(stopping ? "stop" : "resume") the work", navigator: navigator) {
                    do {
                        try await client.orchestrators(stopping ? .stop(agent) : .resume(agent))
                    } catch {
                        if needsGrant { host.clearAssignmentAccess(lead: agent) }
                        throw error
                    }
                }
            }
            .disabled(!allowed)
        }
        if abilities.pin {
            let pinned = sidebar.isPinned(thread)
            let pin = ThreadRowAction.pin(pinned: pinned)
            Button(pin.title, systemImage: pin.systemImage) { pin.perform(thread, hosts: hosts, navigator: navigator) }
        }
        if !abilities.connected {
            Button("\(hostName) is offline", systemImage: "wifi.slash") {}.disabled(true)
        } else {
            if let glance = app?.glance {
                if glance.isFollowing(thread) {
                    Button("Stop Following", systemImage: "rectangle.on.rectangle.slash") { glance.unfollow(thread) }
                } else {
                    Button {
                        do {
                            try glance.follow(thread)
                            navigator.present(.search(.problem(title: "Following on Lock Screen",
                                message: "Updates while Shepherd is open. Enable Notifications for background alerts.")))
                        } catch {
                            let message = (error as? GlanceFailure)?.message ?? error.localizedDescription
                            navigator.present(.search(.problem(title: "Couldn't follow this thread", message: message)))
                        }
                    } label: {
                        Label("Follow on Lock Screen", systemImage: "rectangle.on.rectangle")
                        Text("Updates while Shepherd is open")
                    }
                }
                Button("Notifications for background alerts") { navigator.open(.settings(.notifications)) }
            }
            Section {
                if hosts.host(thread.host)?.supports(RemoteProtocol.nativeThreadTranscriptCapability) == true {
                    Button("Copy Transcript", systemImage: "doc.on.doc") {
                        AgentActions.copyTranscript(thread, hosts: hosts, navigator: navigator)
                    }
                }
                if abilities.rename {
                    Button("Rename…", systemImage: "pencil") { navigator.present(.search(.rename(thread))) }
                }
                if abilities.autoRename, let host = hosts.host(thread.host) {
                    let naming = host.autoRenames.contains(thread.agent)
                    Button(naming ? "Renaming…" : "Auto Rename", systemImage: "sparkle") {
                        AgentActions.run("Couldn’t rename the thread", navigator: navigator) {
                            try await AgentActions.autoRename(thread, hosts: hosts)
                        }
                    }
                    .disabled(naming)
                }
                if let muted = abilities.muted {
                    let mute = ThreadRowAction.mute(muted: muted)
                    Button(muted ? "Unmute Notifications" : "Mute Notifications", systemImage: mute.systemImage) {
                        mute.perform(thread, hosts: hosts, navigator: navigator)
                    }
                }
                if abilities.moveToMac {
                    Button("Move to Mac…", systemImage: "macbook.and.iphone") { navigator.present(.search(.moveToMac(thread))) }
                }
                ThreadGroupItems(thread: thread)
                if !abilities.moveSpaces.isEmpty {
                    Menu("Move to Space", systemImage: "folder") {
                        ForEach(abilities.moveSpaces) { space in
                            Button(space.name) { move(to: space.id) }
                        }
                    }
                }
            }
            Section {
                if abilities.review {
                    Button("Review Uncommitted Changes", systemImage: "plus.forwardslash.minus") { review(pullRequest: false) }
                    Button("Review PR Changes", systemImage: "arrow.triangle.pull") { review(pullRequest: true) }
                }
            }
            if abilities.delete {
                Button(abilities.worktree ? "Delete Worktree Agent…" : "Delete Agent…", systemImage: "trash", role: .destructive) {
                    ThreadRowAction.delete.perform(thread, hosts: hosts, navigator: navigator)
                }
            }
        }
    }

    private func move(to space: SpaceID) {
        let ref = thread
        let hosts = hosts
        AgentActions.run("Couldn’t move the thread", navigator: navigator) {
            try await AgentActions.move(ref, to: space, hosts: hosts)
        }
    }

    /// The review of the thread's own host, at the scope the Mac's item names (`ReviewStore.show(_:)`).
    private func review(pullRequest: Bool) {
        ReviewStores.shared.store(for: thread).show(pullRequest ? .pullRequest : .uncommitted)
        navigator.open(.review(.changes(thread, file: nil)))
    }
}

/// The sidebar's automation row's long press: open it, Run Now or Stop.
struct AutomationKeyMenu: View {
    let key: AutomationKey
    let ask: (AutomationDeliveryReview) -> Void
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let store = AutomationsStore.of(hosts)
        let listed = store.model.row(key)
        Button("Open Loop", systemImage: SHGlyph.loops.symbolName) { AutomationsHooks.open(key, navigator: navigator) }
        if let listed {
            if listed.live {
                Button("Stop…", systemImage: "stop") { AutomationsHooks.open(key, navigator: navigator) }
                    .disabled(!listed.abilities.stop)
            } else {
                Button("Run Now", systemImage: "play") {
                    store.requestDelivery(key, .run, ask: ask)
                }
                    .disabled(!listed.abilities.run)
            }
            if let reason = listed.abilities.readOnlyReason {
                Button(reason) {}.disabled(true)
            }
        }
    }
}

/// Add to Group ▸ and Remove from Group, while the thread's Mac has Thread groups on (`threadGroups.v1`): the groups any paired Mac's
/// threads are in, and New Group….
private struct ThreadGroupItems: View {
    let thread: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if let host = hosts.host(thread.host), host.supports(RemoteProtocol.threadGroupsCapability) {
            let current = host.agent(thread.agent)?.group
            var seen = Set<String>()
            let groups = hosts.hosts.flatMap { $0.state.agents.compactMap(\.group) }
                .filter { $0.id != current?.id && seen.insert($0.id).inserted }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Menu("Add to Group", systemImage: SHGlyph.threadGroup.symbolName) {
                ForEach(groups, id: \.id) { group in
                    Button(group.name) { set(group) }
                }
                Button("New Group…", systemImage: "plus") { navigator.present(.search(.nameGroup(threads: [thread], group: nil))) }
            }
            if current != nil {
                Button("Remove from Group", systemImage: "rectangle.stack.badge.minus") { set(nil) }
            }
        }
    }

    private func set(_ group: ThreadGroup?) {
        let (ref, hosts) = (thread, hosts)
        AgentActions.run("Couldn’t change the thread’s group", navigator: navigator) {
            try await AgentActions.setGroup(ref, group, hosts: hosts)
        }
    }
}
