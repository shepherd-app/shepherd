import AppKit
import ShepherdSidebar
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

// Orchestrators stand where Projects were. Whether they exist is the local host's to say: it advertises `.orchestrators` only
// while its own switch is on (`.orchestratorsExperiment` says it has the switch), and nothing here is a local preference. An
// older host keeps Projects as it was; an updated one never serves them. An Orchestrator is a thread (`Agent.orchestrator`), so
// it has no page of its own.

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

    /// The host's list changed (`remoteHosts.onProjectionChanged`). Orchestrators going off, or Projects ceasing to be served,
    /// closes the page that was on screen, as Projects going off does, so coming back on reopens nothing.
    func localHostOrchestratorsMayHaveChanged() {
        let now = orchestratorsHost
        guard now.known, now != orchestratorsRemembered else { return }
        orchestratorsRemembered = now
        if !now.enabled { projectsExperimentChanged() }
    }

    /// New Orchestrator: the New thread page, whose thread will dispatch its work to threads of its own.
    func newOrchestrator() {
        guard orchestratorsAvailable else { return }
        openNewThread()
        newThread.orchestrator = true
    }

    /// The Orchestrator of a thread on this Mac or a paired one; nil for any other thread.
    func orchestrator(_ row: SidebarRowID) -> OrchestratorLead? {
        switch row {
        case .local(let id): state.agents.first { $0.id == id }?.orchestrator
        case .remote(let ref): remoteHosts.connections.first { $0.id == ref.hostID }?.state.agents.first { $0.id == ref.agentID }?.orchestrator
        case .design, .remoteDesign, .dispatch: nil
        }
    }

    /// Clear Past Work: drops the Orchestrator's settled history (merged, done and stopped rows no open work
    /// references) on the Mac it runs on. Nothing clearable is a no-op, so the Past work header offers it unconditionally.
    func clearOrchestratorPastWork(_ row: SidebarRowID) {
        Task {
            do {
                switch row {
                case .local(let id):
                    guard let host = try remoteHosts.thisMacHost() else { throw RemoteHostClientError.disconnected }
                    try await host.orchestrators(.clearPastWork(id))
                case .remote(let ref): try await remoteHosts.clearOrchestratorPastWork(ref)
                case .design, .remoteDesign, .dispatch: return
                }
            } catch { remoteActionError = "Couldn’t clear past work: \(error)" }
        }
    }

    /// Opens the pull request a report of `row`'s names, while its work list still has it. It reads the workspace only as an open card asks.
    func workReportPullRequests(_ row: SidebarRowID) -> WorkReportPullRequests {
        WorkReportPullRequests(key: row) { [weak self] work, number in
            guard let pull = self?.orchestrator(row)?[work]?.pullRequest, pull.number == number, let url = URL(string: pull.url) else { return nil }
            return { NSWorkspace.shared.open(url) }
        }
    }

    /// Stop all work, and Resume: the Orchestrator and every thread it dispatched, on the Mac it runs on.
    func setOrchestratorStopped(_ row: SidebarRowID, _ stopped: Bool) {
        Task {
            do {
                switch row {
                case .local(let id):
                    guard let host = try remoteHosts.thisMacHost() else { throw RemoteHostClientError.disconnected }
                    try await host.orchestrators(stopped ? .stop(id) : .resume(id))
                case .remote(let ref): try await remoteHosts.orchestrator(ref, stopped: stopped)
                case .design, .remoteDesign, .dispatch: return
                }
            } catch { remoteActionError = "Couldn’t \(stopped ? "stop" : "resume") the work: \(error)" }
        }
    }
}
