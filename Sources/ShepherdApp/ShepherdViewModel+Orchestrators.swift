import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Orchestrators replace the Projects experience when this Mac's host negotiates `.orchestrators`. An older host keeps Projects as
// it was; a new one never falls back to them. The page reuses the `.project` destination so no sidebar module changes.

extension ShepherdViewModel {
    /// The background host on this Mac offers Orchestrators. Once seen this launch it stays true across a reconnect, so a dropped
    /// connection doesn't bring the old Projects back for a moment.
    var orchestratorsAvailable: Bool {
        if let client = try? remoteHosts.thisMacHost() {
            let supported = client.supports(.orchestrators)
            if supported != orchestratorsOffered { orchestratorsOffered = supported }
            return supported
        }
        return orchestratorsOffered
    }

    /// The page behind `.project`: Orchestrators when offered, else Projects while their experiment is on.
    var projectPageAvailable: Bool { orchestratorsAvailable || settings.projectsEnabled }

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
        if selectedRemoteAgent != nil {
            remoteInspectingAgent = nil
            selectedRemoteAgent = nil
        }
        if destination != .project { destination = .project }
    }
}
