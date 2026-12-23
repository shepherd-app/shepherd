import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Orchestrators stand where Projects were. Whether they exist is the local host's to say: it advertises `.orchestrators` only
// while its own switch is on (`.orchestratorsExperiment` says it has the switch), and nothing here is a local preference. An
// older host keeps Projects as it was; an updated one never serves them. The page reuses the `.project` destination so no
// sidebar module changes.

/// What the background host on this Mac last said about Orchestrators and Projects. Nothing is drawn for either until it has.
struct LocalHostOrchestrators: Equatable {
    /// The host answered `hello` this launch, or there is no host to wait for.
    var known = false
    /// The host serves Projects (it lists their capabilities, which an updated host never does).
    var projects = false
    /// The host has the Orchestrators switch (`.orchestratorsExperiment`): it serves no Projects.
    var switchable = false
    /// The switch is on (`.orchestrators`).
    var enabled = false
}

extension ShepherdViewModel {
    /// The host's word while connected, else its last one (`orchestratorsRemembered`, kept across a reconnect so a dropped
    /// connection doesn't flip the sidebar for a moment). Reading it registers the connection's phase and capability list, so a
    /// change from any device redraws what read it.
    var orchestratorsHost: LocalHostOrchestrators {
        // No host connection at all (a model with no host): there is nothing to wait for, and Projects are this Mac's own.
        guard let connection = remoteHosts.localHost else { return orchestratorsRemembered ?? LocalHostOrchestrators(known: true, projects: true) }
        _ = connection.capabilityRevision
        if connection.phase == .connected {
            let capabilities = connection.capabilities
            if !capabilities.isEmpty {
                return LocalHostOrchestrators(known: true,
                                              projects: capabilities.contains(RemoteProtocol.projectsExperimentCapability)
                                                  && capabilities.contains(RemoteProtocol.logicalProjectsCapability),
                                              switchable: capabilities.contains(RemoteProtocol.orchestratorsExperimentCapability),
                                              enabled: capabilities.contains(RemoteProtocol.orchestratorsCapability))
            }
        }
        return orchestratorsRemembered ?? LocalHostOrchestrators()
    }

    /// The local host serves Orchestrators now.
    var orchestratorsAvailable: Bool { orchestratorsHost.enabled }

    /// The local host has the Orchestrators switch (Settings ▸ Experiments shows its row).
    var orchestratorsSwitchable: Bool { orchestratorsHost.switchable }

    /// The local host still serves Projects: it answered and said so (their capabilities), and has no Orchestrators or switch
    /// for them. Silence, before the host's hello or from a host that serves none, is not support.
    var legacyProjectsServed: Bool {
        let host = orchestratorsHost
        return host.known && host.projects && !host.switchable && !host.enabled
    }

    /// The page behind `.project`: Orchestrators when on, else Projects while their experiment is on.
    var projectPageAvailable: Bool { orchestratorsAvailable || projectsEnabled }

    /// The host's list changed (`remoteHosts.onProjectionChanged`). Orchestrators going off, or Projects ceasing to be served,
    /// closes the page that was on screen, as Projects going off does, so coming back on reopens nothing.
    func localHostOrchestratorsMayHaveChanged() {
        let now = orchestratorsHost
        guard now.known, now != orchestratorsRemembered else { return }
        orchestratorsRemembered = now
        if !now.enabled { projectsExperimentChanged() }
    }

    /// The lead conversations and work, over the local host's connection. Nil until that connection exists.
    var orchestrators: OrchestratorsModel? {
        guard orchestratorsAvailable else { return nil }
        guard let client = try? remoteHosts.thisMacHost() else { return madeOrchestrators }
        if let made = madeOrchestrators, made.host === client { return made }
        let model = OrchestratorsModel(client: OrchestratorClient(client: client), host: client, carrying: madeOrchestrators)
        madeOrchestrators = model
        return model
    }

    /// A lead in the main column.
    func openOrchestrator(_ id: OrchestratorID) {
        guard let model = orchestrators else { return }
        model.select(id)
        showOrchestrators()
    }

    /// New Orchestrator: a blank conversation. The host learns of it with the first message.
    func newOrchestrator() {
        guard let model = orchestrators else { return }
        model.newLead()
        showOrchestrators()
    }

    private func showOrchestrators() {
        leaveSidebarList()
        if selectedRemoteAgent != nil {
            remoteInspectingAgent = nil
            selectedRemoteAgent = nil
        }
        if destination != .project { destination = .project }
    }
}
