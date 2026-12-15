import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

extension MobileHosts {
    /// The threads working now, on every connected host that can be asked
    /// (`StopAllWorking.targets`); a host too old for native threads is refused by name
    /// instead of being sent requests it cannot answer.
    func stopAllTargets(includeProjects: Bool) -> (targets: [StopAllWorking.Target], refusedHosts: [String]) {
        let all = hosts.filter { $0.phase.isConnected }
            .flatMap { StopAllWorking.targets(host: $0.id, in: $0.state, includeProjects: includeProjects) }
        let split = StopAllWorking.runnable(all) { host($0)?.supports(RemoteProtocol.nativeThreadCapability) == true }
        return (split.targets, split.refusedHosts.map { host($0)?.name ?? "Another Mac" })
    }

    var workingThreads: [StopAllWorking.Target] { stopAllTargets(includeProjects: false).targets }
}

/// What a window's Stop all working threads is asking or has just done.
@MainActor @Observable
final class StopAllWorkingModel {
    /// The threads the confirm names, until the person answers it.
    var confirming: [StopAllWorking.Target]?
    /// The same with Project workers and coordinators included, when that asks for more.
    var confirmingProjects: [StopAllWorking.Target]?
    /// Hosts too old to ask, named in the confirm.
    var refusedHosts: [String] = []
    /// What the last run did, until the person has read it.
    var outcome: StopAllWorking.Outcome?

    /// Asks, with the threads-only set, the Project-inclusive set when it asks for more,
    /// and the hosts too old to ask — the menu button and the ⌥⌘. command ask the same way.
    func ask(hosts: MobileHosts) {
        let threads = hosts.stopAllTargets(includeProjects: false)
        let projects = hosts.stopAllTargets(includeProjects: true)
        confirming = threads.targets
        confirmingProjects = projects.targets.count != threads.targets.count ? projects.targets : nil
        refusedHosts = projects.refusedHosts
    }

    func stop(_ targets: [StopAllWorking.Target], hosts: MobileHosts) {
        confirming = nil
        confirmingProjects = nil
        refusedHosts = []
        Task {
            outcome = await StopAllWorking.run(targets) { target, request in
                guard let client = hosts.host(target.host)?.connectedClient else { throw RemoteHostClientError.disconnected }
                return try await client.nativeThread(agentID: target.agent, request: request)
            }
        }
    }
}

/// Home's overflow menu: Stop all working threads. It only asks; the window's root presents the
/// confirm and the result (`StopAllWorkingDialogs`), once, however many menus the layout draws.
struct StopAllWorkingMenu: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let threads = hosts.stopAllTargets(includeProjects: false)
        let projects = hosts.stopAllTargets(includeProjects: true)
        Menu {
            Button(StopAllWorking.menuTitle(count: threads.targets.count), systemImage: "stop.circle", role: .destructive) {
                navigator.stopAll.ask(hosts: hosts)
            }
            .disabled(threads.targets.isEmpty && projects.targets.isEmpty && projects.refusedHosts.isEmpty)
        } label: {
            DuoStripLabel("More", systemImage: "ellipsis")
        }
    }
}

/// The confirm, which names how many threads it stops and the hosts they run on, and the result:
/// "Stopped 3 threads", or what failed and why.
struct StopAllWorkingDialogs: ViewModifier {
    @Bindable var model: StopAllWorkingModel
    @Environment(MobileHosts.self) private var hosts

    func body(content: Content) -> some View {
        content
            .confirmationDialog(StopAllWorking.confirmTitle(count: model.confirming?.count ?? 0),
                                isPresented: Binding(get: { model.confirming != nil }, set: { if !$0 { model.confirming = nil; model.confirmingProjects = nil; model.refusedHosts = [] } }),
                                titleVisibility: .visible, presenting: model.confirming) { targets in
                Button(StopAllWorking.confirmButton, role: .destructive) { model.stop(targets, hosts: hosts) }
                    .disabled(targets.isEmpty)
                if let projects = model.confirmingProjects {
                    Button("Stop All and Project Workers…", role: .destructive) { model.stop(projects, hosts: hosts) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { targets in
                Text(message(for: targets))
            }
            .alert(model.outcome?.title ?? "", isPresented: Binding(get: { model.outcome != nil }, set: { if !$0 { model.outcome = nil } }),
                   presenting: model.outcome) { _ in
                Button("OK") {}
            } message: { outcome in
                Text(outcome.message)
            }
    }

    private func message(for targets: [StopAllWorking.Target]) -> String {
        var lines = [StopAllWorking.confirmMessage]
        if let hostsLine = StopAllWorking.hostsLine(targets, hostName: { hosts.host($0)?.name }) {
            lines.append("Hosts — \(hostsLine).")
        }
        if !model.refusedHosts.isEmpty {
            lines.append("Can't be stopped from here: \(model.refusedHosts.joined(separator: ", ")). Update Shepherd on that Mac.")
        }
        return lines.joined(separator: "\n")
    }
}
