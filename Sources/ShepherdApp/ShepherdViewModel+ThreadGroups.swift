import Foundation
import ShepherdCore
import ShepherdSidebar

/// What the name dialog of a thread group is for: a new group for a thread, or another name for a group's threads.
enum ThreadGroupNameTarget: Identifiable, Hashable {
    case new(SidebarRowID)
    case rename(ThreadGroup, threads: [SidebarRowID])

    var id: Self { self }
}

/// Thread groups (Settings ▸ Experiments ▸ Thread groups). A thread's group is kept by the Mac it runs on (`Agent.group`), so every
/// Mac and device that lists the thread draws the same group; changing one goes to that Mac, as Mute Notifications does.
@MainActor
extension ShepherdViewModel {
    /// Every group the sidebar lists, by name: what Add to Group offers.
    var threadGroups: [ThreadGroup] {
        (sidebarLists.groups + sidebarLists.pinnedGroups).map(\.group)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Puts a thread in `group`, or takes it out of its group with nil.
    func setThreadGroup(_ row: SidebarRowID, _ group: ThreadGroup?) {
        let hosts = remoteHosts, title = "Couldn’t change the thread’s group"
        switch row {
        case .local(let id):
            let ref = localRef(id)
            enqueuePersistence("thread group", failureTitle: title) {
                guard let ref else { throw BackgroundHostClient.HostStarting() }
                try await hosts.agentAction(ref, action: .setGroup(group))
            }
        case .remote(let ref):
            Task {
                do { try await hosts.agentAction(ref, action: .setGroup(group)) } catch { fail(title, error) }
            }
        case .design, .remoteDesign, .dispatch:
            break
        }
    }

    /// The name dialog's answer: a new group with the thread in it, or the group's new name on each of its threads.
    func nameThreadGroup(_ target: ThreadGroupNameTarget, _ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switch target {
        // A name already listed joins that group, as `agent_group` does, rather than drawing a second group of the same name.
        case .new(let row):
            setThreadGroup(row, threadGroups.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? ThreadGroup(name: name))
        case .rename(let group, let threads): for row in threads { setThreadGroup(row, ThreadGroup(id: group.id, name: name)) }
        }
    }

    /// Ungroup: each of the group's threads goes back to its status group.
    func ungroupThreads(_ group: SidebarThreadGroup) {
        for row in group.rows { setThreadGroup(row.id, nil) }
    }
}
