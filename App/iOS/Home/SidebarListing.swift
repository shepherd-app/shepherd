import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// The sidebar's rows on this device: the Mac's own derivation (`SidebarDerivation.lists`, `SidebarLists.items`) run over each paired
/// Mac's pushed state, with this device's pins, completions and what was seen (`FleetSidebarState`) as the Mac's view model keeps them.
extension SidebarThreads {
    /// What the rows draw besides the threads.
    struct Inputs: Equatable {
        var selected: SidebarRowID?
        var designs: Bool
        /// Any paired Mac has Thread groups on (`threadGroups.v1`): grouped threads are listed under their groups.
        var threadGroups = false
        /// The Projects every paired Mac serves, the Mac's rows (`SidebarLogicalProject(ref:project:page:hostName:selected:)`); `showsProjects`
        /// while any connected Mac serves Projects, as the Mac's section shows while Projects are on.
        var projects: [SidebarLogicalProject]
        var showsProjects: Bool
        /// Any paired Mac has Orchestrators on: their section shows, where a new one starts.
        var showsOrchestrators = false
        var archivedProjectsShown: Bool
        var forgePins: [SidebarForgePin]
        var forgePinsProblem: String?
        var unreadRuns: Set<FleetRef>
        var unreadRunCounts: [AutomationKey: Int]
        var triggerStatuses: [AutomationKey: AutomationTriggerStatus]
        /// Each Goal loop's newest cycle: its step word, a waiting Pick.
        var loopCycles: [AutomationKey: LoopCycle] = [:]
    }

    struct Listing: Equatable {
        var items: [SidebarActivityItem]
        /// Done's rows, for Mark all seen.
        var done: [SidebarListRow]
        /// The order the items are in.
        var order: SidebarSectionOrder

        func isThread(at index: Int) -> Bool {
            guard items.indices.contains(index), case .row(let row) = items[index] else { return false }
            return row.context != nil || row.childHost != nil
        }
    }

    private struct Cache {
        var source: SidebarSource
        var state: FleetSidebarState
        var inputs: Inputs
        var collapsed: Set<String>
        var folds: Set<String>
        var order: SidebarSectionOrder
        var listing: Listing
    }

    /// Derived again only when an input changed (as `groups`), never per redraw.
    func listing(_ inputs: Inputs) -> Listing {
        // A host that has not answered since launch lists what it last said as live, not offline (`MobileHost.answered`).
        let hostInputs = hosts.hosts.map { host in
            SidebarSource.Host(id: host.id, name: host.name,
                               state: SidebarSource.presentationState(host.threadState, liveParents: []),
                               offline: !host.phase.isConnected && host.answered, fleetID: host.fleetID)
        }
        let source = SidebarPaired.source(hosts: hostInputs, state: state, designs: inputs.designs, threadGroups: inputs.threadGroups,
                                          triggerStatuses: inputs.triggerStatuses, unreadRunCounts: inputs.unreadRunCounts,
                                          unreadRuns: Set(inputs.unreadRuns.map(\.agent)), loopCycles: inputs.loopCycles)
        let order = SidebarSectionOrder(saved: sectionOrder ?? [])
        if let cached = listingCache as? Cache, cached.source == source, cached.state == state, cached.inputs == inputs,
           cached.collapsed == collapsedSections, cached.folds == openFolds, cached.order == order {
            return cached.listing
        }
        var lists = SidebarDerivation.lists(source, pins: SidebarPaired.pins(state), seen: SidebarPaired.seen(state))
        lists.order = order
        let collapsed = Set(collapsedSections.compactMap(SidebarActivitySection.init(rawValue:)))
        let presented = lists.presented(selected: inputs.selected, shortcuts: false, collapsed: collapsed, openFolds: openFolds)
        // The Mac's own call (`ShepherdViewModel.sidebarActivityItems`): the same sections, in this device's order.
        let items = presented.items(collapsed: collapsed, openRunGroups: openFolds, projects: inputs.projects, showsProjects: inputs.showsProjects, showsOrchestrators: inputs.showsOrchestrators,
                                    archivedProjectsShown: inputs.archivedProjectsShown,
                                    forgePins: inputs.forgePins, forgePinsProblem: inputs.forgePinsProblem)
        let listing = Listing(items: items, done: presented.done, order: order)
        listingCache = Cache(source: source, state: state, inputs: inputs, collapsed: collapsedSections, folds: openFolds, order: order, listing: listing)
        // Selecting a sender, or a thread it sent, shows what it sent; selecting a run opens its automation (as the Mac does).
        foldsHoldingSelection = { [lists] ref in
            let id = SidebarRowID.remote(RemoteAgentRef(hostID: ref.host, agentID: ref.agent))
            var keys: [String] = []
            for row in lists.all where row.id == id {
                keys += [row.fold?.key, row.sentRoot.map(SidebarSent.foldKey)].compactMap { $0 }
            }
            if let automation = lists.automations.first(where: { $0.id == id })?.foldedUnder {
                keys.append(SidebarLists.runGroupKey(automation))
            }
            return keys
        }
        return listing
    }

    func toggle(_ section: SidebarActivitySection) { toggleSection(section.rawValue) }

    /// A header was dropped on another place among the sections.
    func moveSection(_ section: SidebarActivitySection, to landing: SidebarSectionOrder.Landing) {
        setSectionOrder(SidebarSectionOrder(saved: sectionOrder ?? []).moving(section, to: landing).saved)
    }

    func apply(_ move: SidebarSectionMove) {
        if let order = move.result { setSectionOrder(order.saved) }
    }

    /// Mark all seen on Done's header.
    func markSeen(_ rows: [SidebarListRow]) {
        markSeen(refs: rows.compactMap { row in
            guard case .remote(let ref) = row.id else { return nil }
            return FleetRef(host: ref.hostID, agent: ref.agentID)
        })
    }
}
