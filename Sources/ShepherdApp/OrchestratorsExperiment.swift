import Foundation
import Observation
import ShepherdProtocol
import ShepherdRemote

// Settings ▸ Experiments ▸ Orchestrators: the switch is the local host's, changed over its authenticated settings request and
// read back from its capability list, never a preference written here.

/// The pending change and the refusal of this Mac's Orchestrators switch.
@MainActor @Observable
final class OrchestratorsSwitch {
    /// The value being asked of the host, while the request is out.
    var target: Bool?
    /// The host's refusal in its words ("Stop active Orchestrator work before turning this off."), until the next try.
    var problem: String?
}

/// What Settings ▸ Experiments draws for the row.
struct OrchestratorsExperimentRow {
    var isOn: Bool
    /// False while a change is out or the host is away.
    var canChange: Bool
    var problem: String?
    var set: (Bool) -> Void
}

/// What Experiments lists where Projects was (the search follows it): Projects on a host that still serves them, Orchestrators
/// on one with the switch, nothing before the host has answered.
enum ExperimentsSwitchRow {
    case projects, orchestrators, none

    var title: String? {
        switch self {
        case .projects: "Projects"
        case .orchestrators: "Orchestrators"
        case .none: nil
        }
    }
}

extension ShepherdViewModel {
    var experimentsSwitchRow: ExperimentsSwitchRow {
        legacyProjectsServed ? .projects : orchestratorsSwitchable ? .orchestrators : .none
    }

    /// The row, where this Mac's host has the switch; nil on an older host (Projects) and before the host has answered.
    var orchestratorsExperimentRow: OrchestratorsExperimentRow? {
        guard orchestratorsSwitchable else { return nil }
        let pending = orchestratorsSwitch.target
        return OrchestratorsExperimentRow(
            isOn: pending ?? orchestratorsAvailable,
            canChange: pending == nil && remoteHosts.localHost?.phase == .connected,
            problem: orchestratorsSwitch.problem,
            set: { [weak self] on in
                guard let self else { return }
                Task { await self.setOrchestratorsEnabled(on) }
            })
    }

    /// Turns Orchestrators on or off on this Mac's host. The host refuses an off while its Orchestrators work is active; the
    /// switch then stays where the host has it and the refusal shows under the row.
    func setOrchestratorsEnabled(_ on: Bool) async {
        let switcher = orchestratorsSwitch
        guard switcher.target == nil else { return }
        switcher.problem = nil
        switcher.target = on
        defer { switcher.target = nil }
        do {
            guard let host = try remoteHosts.thisMacHost() else { throw RemoteHostClientError.disconnected }
            try await host.hostSettings(.change(.orchestratorsEnabled(on)))
        } catch RemoteHostClientError.rejected(_, let message) {
            switcher.problem = message
        } catch {
            switcher.problem = "Couldn’t reach this Mac’s host: \(error)"
        }
    }
}
