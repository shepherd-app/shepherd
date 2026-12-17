import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Orchestrators belong to a paired host. The phone owns presentation, the draft and the selection; the host's read model
/// (`OrchestratorClient`) is made once per connection and kept across reconnects, so a draft or an open conversation survives them.
@MainActor @Observable
final class MobileOrchestrators {
    struct Owner: Identifiable, Equatable {
        let id: UUID
        let name: String
        let connected: Bool
        /// The host serves Orchestrators now (`Capability.orchestrators`): its switch is on.
        let supported: Bool
        /// The host has the Orchestrators switch (`Capability.orchestratorsExperiment`): it never serves legacy Projects.
        var updated = false
    }

    /// One host's conversation state.
    @MainActor
    final class Session {
        let client: OrchestratorClient
        let transport: ObjectIdentifier
        /// Each lead's own composer state (its images waiting beside the draft), kept while another lead is open and across
        /// reconnects, as the draft is.
        private var composers: [OrchestratorID: ComposerState] = [:]

        init(client: OrchestratorClient, transport: ObjectIdentifier) {
            self.client = client
            self.transport = transport
        }

        func composer(for lead: OrchestratorID) -> ComposerState {
            if let state = composers[lead] { return state }
            let state = ComposerState()
            composers[lead] = state
            return state
        }

        /// A replacement connection to the same host keeps what each lead's composer held.
        func adopt(_ previous: Session) { composers = previous.composers }
    }

    private(set) var owners: [Owner] = []
    /// Written only while tracking the hosts, never from a view's body.
    private(set) var sessions: [UUID: Session] = [:]
    /// What tracking reads back, so it never observes what it writes.
    @ObservationIgnored private var live: [UUID: Session] = [:]
    // A host may turn off from another device while a draft or a retry is pending.
    // Keep those private to that pairing without offering the conversation while off.
    @ObservationIgnored private var hidden: [UUID: Session] = [:]
    @ObservationIgnored private var knownOwners: [Owner] = []
    /// Hosts being read now: a sidebar, a list and a conversation all keep fresh, but one read at a time goes out.
    @ObservationIgnored private var reading: Set<UUID> = []
    @ObservationIgnored let hosts: MobileHosts
    @ObservationIgnored private let projects: MobileProjects

    init(hosts: MobileHosts, projects: MobileProjects) {
        self.hosts = hosts
        self.projects = projects
        track()
    }

    /// A connected host serves Orchestrators: one can be started here.
    var serving: Bool { owners.contains { $0.connected && $0.supported } }

    /// What stands where Projects did (the phone's tab, the sidebar, Go to): Orchestrators while a host serves them, an older
    /// host's Projects as they were, and neither when only hosts with the Orchestrators switch are paired and it is off.
    var entry: OrchestratorPresentation.ProjectsEntry {
        // A host with the switch never serves legacy Projects, whatever it advertises.
        let retired = Set(owners.filter(\.updated).map(\.id))
        let projectsServing = projects.owners.contains { $0.connected && $0.supported && !retired.contains($0.id) }
        let hasProjects = projects.rows.contains { row in
            if case .host(let id) = row.ref.home { return !retired.contains(id) }
            return true
        }
        return OrchestratorPresentation.entry(serving: serving, hasSession: !sessions.isEmpty, projectsServing: projectsServing,
                                              hasProjects: hasProjects)
    }

    /// Orchestrators stand where Projects did.
    var replacesProjects: Bool { entry == .orchestrators }

    func owner(_ host: UUID) -> Owner? { owners.first { $0.id == host } }

    func session(_ host: UUID) -> Session? { sessions[host] }

    /// The hosts that have leads to list, and where a new one can start, in the order they were paired.
    var listed: [Owner] { owners.filter { sessions[$0.id] != nil } }

    // MARK: Actions

    /// Opens a lead's conversation in this host's client, which keeps the draft left in the one it replaces.
    func select(_ id: OrchestratorID, host: UUID) {
        sessions[host]?.client.select(id)
    }

    /// A blank conversation: no name, folder or team. Nothing starts until the first send.
    func startNew(host: UUID) {
        sessions[host]?.client.newLead()
    }

    /// Reads the host's leads and the open conversation again while a screen shows them; ends with the task.
    func keepFresh(host: UUID) async {
        while !Task.isCancelled {
            if let session = sessions[host], owner(host)?.connected == true, reading.insert(host).inserted {
                await session.client.refresh()
                reading.remove(host)
            }
            try? await Task.sleep(for: MobileLayout.orchestratorRefresh)
        }
    }

    func keepFreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for owner in owners where owner.supported {
                group.addTask { [self] in await keepFresh(host: owner.id) }
            }
        }
    }

    func forget(_ host: UUID) {
        hidden[host] = nil
        live[host] = nil
        sessions[host] = nil
        knownOwners.removeAll { $0.id == host }
        owners.removeAll { $0.id == host }
    }

    // MARK: Hosts

    private func track() {
        withObservationTracking {
            var next: [UUID: Session] = [:]
            var owners: [Owner] = []
            for host in hosts.hosts {
                let client = host.connectedClient
                let supported = host.supports(Capability.orchestrators.rawValue)
                owners.append(.init(id: host.id, name: host.name, connected: client != nil, supported: supported,
                                    updated: host.supports(RemoteProtocol.orchestratorsExperimentCapability)))
                // A host that dropped keeps what it showed, offline; one that no longer serves Orchestrators shows none.
                guard supported else {
                    if let current = live[host.id] { hidden[host.id] = current }
                    continue
                }
                let old = live[host.id] ?? hidden.removeValue(forKey: host.id)
                guard let client else {
                    if let old { next[host.id] = old }
                    continue
                }
                let transport = ObjectIdentifier(client)
                if let old, old.transport == transport {
                    next[host.id] = old
                    continue
                }
                let session = Session(client: OrchestratorClient(client: client), transport: transport)
                if let old {
                    // A new connection to the same host: the same conversation and the same words.
                    session.client.restoreSession(from: old.client)
                    session.adopt(old)
                }
                next[host.id] = session
            }
            if knownOwners != owners {
                hidden = hidden.filter { id, _ in owners.contains { $0.id == id } }
                knownOwners = owners
                self.owners = owners
            }
            if Set(live.keys) != Set(next.keys) || live.contains(where: { next[$0.key] !== $0.value }) {
                live = next
                sessions = next
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
    }
}

extension MobileLayout {
    /// How often an open Orchestrator screen reads the host again.
    static let orchestratorRefresh: Duration = .seconds(3)
    /// The inspector beside the conversation (iPad, an open iPhone Duo): the Mac's right pane.
    static let orchestratorInspectorWidth: CGFloat = 380
    /// The conversation's least width beside the inspector. Narrower windows use the phone's drill-in.
    static let orchestratorConversationMinWidth: CGFloat = 420
}
