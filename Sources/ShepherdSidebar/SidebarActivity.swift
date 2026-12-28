import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Activity groups are view state, not part of the host's workspace or wire protocol.
public enum SidebarActivitySection: String, CaseIterable, Hashable, Sendable {
    case done, pinned, needsYou, working, recents, designs
    /// Active automations (This Mac's and each host's), one row each, with their run threads folded under them.
    case automations
    /// The new Projects (ProjectLead boards). Its rows are `SidebarLogicalProject`s, not thread rows.
    case projects
    /// Orchestrators (`Agent.orchestrator`), each with the threads it dispatched under it. One that asks you is in Needs you.
    case orchestrators
    /// Thread groups (Settings ▸ Experiments ▸ Thread groups): a row per group, its threads under it.
    case groups

    /// Its header's identity in the list, to scroll to.
    public var headerID: String { "header.\(rawValue)" }

    public var title: String {
        switch self {
        case .pinned: "Pinned"
        case .needsYou: "Needs you"
        case .working: "Working"
        case .done: "Done"
        case .recents: "Recents"
        case .designs: "Designs"
        case .automations: "Loops"
        case .projects: "Projects"
        case .orchestrators: "Orchestrators"
        case .groups: "Groups"
        }
    }
}

/// The identity of a sent thread's row under its sender: the thread's row in Needs you has the same thread id.
public struct SentRowID: Hashable { let row: SidebarRowID }

/// The identity of a thread's row under its group: its row in Needs you has the same thread id.
public struct GroupRowID: Hashable { let row: SidebarRowID }

/// The identity of a loop's waiting Pick in Needs you: the loop's own row in Loops has its key.
public struct LoopPickRowID: Hashable { let key: AutomationKey }

/// A flat, stable-id lazy list. Folding removes rows, never the section's count.
public enum SidebarActivityItem: Identifiable, Equatable {
    case header(SidebarActivitySection, count: Int, collapsed: Bool)
    case row(SidebarListRow)
    /// `lead` is the sender whose settled threads it folds: Clear Past Work acts on it.
    case pastWork(SidebarFold, count: Int, lead: SidebarRowID)
    /// An active automation in Automations; `expanded` is nil while it has no runs to fold.
    case automation(SidebarAutomation, expanded: Bool?)
    case project(SidebarLogicalProject)
    /// The Projects list's last row while something is archived: "Show archived (N)" or "Hide archived".
    case archivedProjects(count: Int, shown: Bool)
    /// A pull request or issue pinned from Issues & PRs, in Pinned (PRSidebarPinned).
    case forgePin(SidebarForgePin)
    /// Why Pinned can't show its pull requests and issues (their file on the host is damaged).
    case forgePinsProblem(String)
    /// A thread group's row in Groups or Pinned; its threads follow while it is open.
    case group(SidebarThreadGroup, open: Bool)

    /// The section a header is for; nil for a row.
    public var section: SidebarActivitySection? {
        if case .header(let section, _, _) = self { section } else { nil }
    }

    public var id: AnyHashable {
        switch self {
        case .header(let section, _, _): AnyHashable(section.headerID)
        case .pastWork(let fold, _, _): AnyHashable(fold.key)
        case .row(let row):
            row.groupMember ? AnyHashable(GroupRowID(row: row.id)) : row.fleetNested ? AnyHashable(SentRowID(row: row.id)) : AnyHashable(row.id)
        // A loop's waiting Pick in Needs you is a second row for the same automation.
        case .automation(let automation, _): automation.pick ? AnyHashable(LoopPickRowID(key: automation.key)) : AnyHashable(automation.key)
        case .project(let project): AnyHashable(project.ref)
        case .archivedProjects: AnyHashable("archivedProjects")
        case .forgePin(let pin): AnyHashable(pin.ref)
        case .forgePinsProblem: AnyHashable("forgePinsProblem")
        case .group(let group, _): AnyHashable("group." + group.id)
        }
    }
}

extension [SidebarActivityItem] {
    /// The sections with a header, in order.
    public var shownSections: [SidebarActivitySection] {
        compactMap(\.section)
    }

    /// The identities of what a section lists, its header's among them.
    public func ids(in section: SidebarActivitySection) -> Set<AnyHashable> {
        var ids = Set<AnyHashable>(), inside = false
        for item in self {
            if let next = item.section { inside = next == section }
            if inside { ids.insert(item.id) }
        }
        return ids
    }

    /// What to scroll to for a thread: the list's identity of its first row, which for a nested or grouped row isn't the
    /// thread's own id.
    public func scrollID(of row: SidebarRowID) -> AnyHashable {
        first { item in
            if case .row(let listed) = item { listed.id == row } else { false }
        }?.id ?? AnyHashable(row)
    }
}

extension SidebarLists {
    /// Needs you, then the rest in this device's order (`SidebarSectionOrder`). Projects are not thread rows, so theirs are empty here and
    /// `items` draws them in their place. Automations' rows are its run threads, which `items` folds under `automationRows`.
    public var sections: [(section: SidebarActivitySection, rows: [SidebarListRow])] {
        // Groups is listed only while there are any (Thread groups on).
        ([.needsYou] + order.sections).filter { $0 != .groups || !groups.isEmpty }.map { ($0, rows(of: $0)) }
    }

    private func rows(of section: SidebarActivitySection) -> [SidebarListRow] {
        switch section {
        case .needsYou: needsYou
        case .designs: designs
        case .automations: automations
        case .projects: []
        case .orchestrators: orchestrators
        case .groups: groups.flatMap(\.rows)
        case .working: working
        case .done: done
        case .pinned: pinned + pinnedGroups.flatMap(\.rows)
        case .recents: recents
        }
    }

    /// `openRunGroups` holds the open automations' keys (`runGroupKey`); a closed one's runs aren't visible.
    /// A thread drawn twice (in Needs you, and under its starter or group) is walked once, at its first row.
    public func visibleRows(collapsed: Set<SidebarActivitySection>, openRunGroups: Set<String> = []) -> [SidebarListRow] {
        var seen = Set<SidebarRowID>()
        // Deduped last: with Needs you folded, the second row is still reached.
        return sections.flatMap { collapsed.contains($0.section) ? [] : $0.rows.foldingSent(open: openRunGroups) }
            .filter { row in row.foldedUnder.map { openRunGroups.contains(Self.runGroupKey($0)) } ?? true }
            .filter { row in !row.groupMember || !openRunGroups.contains("group.closed:" + (row.group?.id ?? "")) }
            .filter { seen.insert($0.id).inserted }
    }

    /// An Activity automation's open key, remembered beside the space tree's (`SidebarRunGroupRow.key`).
    public static func runGroupKey(_ automation: AutomationKey) -> String {
        "runs.open:activity:\(automation.host.uuidString):\(automation.automation.rawValue)"
    }

    /// `selectedAutomation`: the automation the Automations page shows, marked on its row. `showsProjects` false (Projects off, or no
    /// paired Mac serves them) leaves out that section. The Mac's sidebar and the touch sidebars (iPhone, iPhone Duo, iPad) both list these
    /// items, so all have the same sections, each device in its own order.
    public func items(collapsed: Set<SidebarActivitySection>, openRunGroups: Set<String> = [], projects: [SidebarLogicalProject] = [],
               showsProjects: Bool = true, showsOrchestrators: Bool = false, archivedProjectsShown: Bool? = nil,
               selectedAutomation: AutomationKey? = nil, forgePins: [SidebarForgePin] = [],
               forgePinsProblem: String? = nil) -> [SidebarActivityItem] {
        func threadItems(_ rows: [SidebarListRow]) -> [SidebarActivityItem] {
            var result: [SidebarActivityItem] = []
            for row in rows {
                result.append(.row(row))
                if let past = row.pastDisclosure {
                    let fold = SidebarFold(key: past.key, open: openRunGroups.contains(past.key))
                    result.append(.pastWork(fold, count: past.count, lead: past.lead))
                }
            }
            return result
        }
        func block(_ section: SidebarActivitySection, _ rows: [SidebarListRow]) -> [SidebarActivityItem] {
            guard !rows.isEmpty else { return [] }
            let folded = collapsed.contains(section)
            // A thread under its sender is counted with the sender; a starting thread isn't active yet.
            return [.header(section, count: rows.count { !$0.fleetNested && (section != .working || !$0.isStarting) }, collapsed: folded)] + (folded ? [] : threadItems(rows))
        }
        var items: [SidebarActivityItem] = []
        for (section, rows) in sections {
            // Whether or not there are any: the header and its New project chip are the way to make the first one.
            if section == .projects {
                if showsProjects { items += projectBlock(projects, collapsed: collapsed, archivedShown: archivedProjectsShown) }
                continue
            }
            if section == .automations {
                items += automationBlock(collapsed: collapsed, openRunGroups: openRunGroups, selected: selectedAutomation)
                continue
            }
            // Its header is where the first one is made, so it shows without any where the host offers them.
            if section == .orchestrators, rows.isEmpty, showsOrchestrators {
                items.append(.header(.orchestrators, count: 0, collapsed: collapsed.contains(.orchestrators)))
                continue
            }
            if section == .groups {
                if !groups.isEmpty {
                    let folded = collapsed.contains(.groups)
                    items.append(.header(.groups, count: groups.count, collapsed: folded))
                    if !folded { items += groupItems(groups, openRunGroups: openRunGroups) }
                }
                continue
            }
            // Pinned threads and groups, then pinned pull requests and issues (or why they can't show), under one header.
            if section == .pinned, !forgePins.isEmpty || forgePinsProblem != nil || !pinnedGroups.isEmpty {
                let folded = collapsed.contains(.pinned)
                items.append(.header(.pinned, count: pinned.count { !$0.fleetNested } + pinnedGroups.count + forgePins.count, collapsed: folded))
                if !folded {
                    items += threadItems(pinned) + groupItems(pinnedGroups, openRunGroups: openRunGroups)
                    items += forgePins.map(SidebarActivityItem.forgePin)
                    items += forgePinsProblem.map { [SidebarActivityItem.forgePinsProblem($0)] } ?? []
                }
                continue
            }
            if section == .needsYou {
                items += needsYouBlock(rows, collapsed: collapsed, threads: threadItems)
                continue
            }
            items += block(section, rows)
        }
        return items
    }

    /// Each group's row, its threads under it unless it is folded.
    private func groupItems(_ groups: [SidebarThreadGroup], openRunGroups: Set<String>) -> [SidebarActivityItem] {
        groups.flatMap { group in
            let open = !openRunGroups.contains(group.foldKey)
            return [SidebarActivityItem.group(group, open: open)] + (open ? group.rows.map(SidebarActivityItem.row) : [])
        }
    }

    /// One row per active automation, its runs under it while open; omitted while none is active.
    private func automationBlock(collapsed: Set<SidebarActivitySection>, openRunGroups: Set<String>,
                                 selected: AutomationKey?) -> [SidebarActivityItem] {
        guard !automationRows.isEmpty else { return [] }
        let folded = collapsed.contains(.automations)
        var items: [SidebarActivityItem] = [.header(.automations, count: automationRows.count, collapsed: folded)]
        guard !folded else { return items }
        let runs = Dictionary(grouping: automations, by: \.foldedUnder)
        for var automation in automationRows {
            automation.selected = automation.key == selected
            let open = openRunGroups.contains(Self.runGroupKey(automation.key))
            items.append(.automation(automation, expanded: automation.runs > 0 ? open : nil))
            if open { items += (runs[automation.key] ?? []).map(SidebarActivityItem.row) }
        }
        return items
    }

    /// Needs you: each loop's waiting Pick (as a row for its loop), then the threads waiting on you.
    private func needsYouBlock(_ rows: [SidebarListRow], collapsed: Set<SidebarActivitySection>,
                               threads: ([SidebarListRow]) -> [SidebarActivityItem]) -> [SidebarActivityItem] {
        let picks = automationRows.filter(\.waitsOnPick).map { automation in
            var pick = automation
            pick.pick = true
            return pick
        }
        guard !rows.isEmpty || !picks.isEmpty else { return [] }
        let folded = collapsed.contains(.needsYou)
        let header = SidebarActivityItem.header(.needsYou, count: picks.count + rows.count { !$0.fleetNested }, collapsed: folded)
        return [header] + (folded ? [] : picks.map { .automation($0, expanded: nil) } + threads(rows))
    }

    private func projectBlock(_ projects: [SidebarLogicalProject], collapsed: Set<SidebarActivitySection>, archivedShown: Bool?) -> [SidebarActivityItem] {
        let folded = collapsed.contains(.projects)
        let list = SidebarProjectList(projects, archivedShown: archivedShown)
        let toggle: [SidebarActivityItem] = list.showsToggle ? [.archivedProjects(count: list.archivedCount, shown: archivedShown == true)] : []
        return [.header(.projects, count: list.activeCount, collapsed: folded)] + (folded ? [] : list.rows.map(SidebarActivityItem.project) + toggle)
    }
}

