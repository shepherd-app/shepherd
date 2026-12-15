import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Stop all working threads: the Agent menu's item, its ⌥⌘. chord and the palette's command.
/// Every thread whose turn is working, on this Mac and on each connected host, stops through its
/// own Stop (`StopAllWorking`). The confirm names the count and the hosts; Project workers and
/// coordinators join only when the confirm's checkbox is ticked (threads only by default); a
/// host too old to be asked is refused by name in the confirm, never sent requests.
@MainActor
extension ShepherdViewModel {
    /// What the confirm asks, as one snapshot: the threads-only set, the set with Projects
    /// included, and the hosts refused either way (their names), for `StopWorkingDialog`.
    struct StopAllRequest: Hashable {
        var threads: [StopAllWorking.Target]
        var withProjects: [StopAllWorking.Target]
        var refusedHosts: [String]
    }

    /// The threads working now (the default, threads-only set): this Mac's, then each
    /// connected host's that can be asked. The Agent menu's count reads this.
    var workingThreads: [StopAllWorking.Target] {
        stopAllTargets(includeProjects: false).targets
    }

    /// Every running agent Stop all would stop with `includeProjects`, across the fleet, minus
    /// the hosts too old to ask — whose names come back as refusals instead.
    func stopAllTargets(includeProjects: Bool) -> (targets: [StopAllWorking.Target], refusedHosts: [String]) {
        var targets: [StopAllWorking.Target] = []
        var refusedHosts: [String] = []
        func add(host: UUID, name: String, state: ShepherdState, supports: Bool) {
            let found = StopAllWorking.targets(host: host, in: state, includeProjects: includeProjects)
            if supports {
                targets += found
            } else if !found.isEmpty, !refusedHosts.contains(name) {
                refusedHosts.append(name)
            }
        }
        if let local = remoteHosts.localHost {
            add(host: local.id, name: stopAllHostName(local.id) ?? "This Mac", state: state, supports: true)
        }
        for connection in remoteHosts.connections where connection.phase == .connected {
            add(host: connection.id, name: connection.config.name, state: connection.state,
                supports: connection.supportsNativeThread)
        }
        return (targets, refusedHosts)
    }

    /// A host's name for the confirm's hosts line: This Mac here, each Mac's own name abroad.
    func stopAllHostName(_ host: UUID) -> String? {
        if let local = remoteHosts.localHost, local.id == host { return "This Mac" }
        return remoteHosts.connections.first { $0.id == host }?.config.name
    }

    /// Asks first, naming the count and hosts; nothing working beeps like the other menu
    /// commands, but a fleet whose working threads all sit on hosts too old to ask still asks —
    /// so the refusal is shown by name instead of leaving a beep to guess at.
    func requestStopAll() {
        let threads = stopAllTargets(includeProjects: false)
        let withProjects = stopAllTargets(includeProjects: true)
        guard !threads.targets.isEmpty || !withProjects.targets.isEmpty || !withProjects.refusedHosts.isEmpty else { NSSound.beep(); return }
        stopAllConfirm = .init(threads: threads.targets, withProjects: withProjects.targets,
                                refusedHosts: withProjects.refusedHosts)
    }

    func confirmStopAll(_ targets: [StopAllWorking.Target]) {
        stopAllConfirm = nil
        Task {
            let outcome = await StopAllWorking.run(targets) { [remoteHosts] target, request in
                try await remoteHosts.nativeThread(RemoteAgentRef(hostID: target.host, agentID: target.agent), request: request)
            }
            actionError = ActionError(title: outcome.title, message: outcome.message)
        }
    }
}
