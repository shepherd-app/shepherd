import SwiftUI
import ShepherdUI
import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// The sidebar (SHNavigation; Main, Running, NavNewThread, NavAutomations, NavHosts): the top bar
/// with Search and Hide sidebar, the destinations (New thread, Automations, More ▸ Hosts and
/// Extensions), activity groups, Designs, and the footer with the Mac's user and Settings.
/// Subagents have no rows; their questions go to their parent agent.
///
/// Activity groups are one lazy list: a fleet runs to hundreds of threads, and only the rows
/// on screen are built. Each row is a plain value compared before it redraws, so a status report
/// or a selection redraws the rows it changed and nothing else.
struct SidebarView: View {
    var vm: ShepherdViewModel
    /// While the window cannot be seen the sidebar rests: its changes land at once and its clocks stop.
    @Environment(\.mainWindowVisible) private var windowVisible
    private var updater: AppUpdater { .shared }

    var body: some View {
        let _ = SHRenderProbe.tick("shell.sidebar")
        let keys = vm.keybindings
        SHSidebar(topBar: SHSidebarTopBar(searchShortcut: keys.display(.commandPalette), hideShortcut: keys.display(.toggleSidebar),
                                          search: { vm.toggleCommandPalette() }, hide: { vm.toggleSidebar() })) {
            // Issues & PRs lists its pull requests and issues here, in place of the destinations.
            if vm.shownDestination == .forge {
                ForgeSidebarPanel(vm: vm)
            } else {
                VStack(spacing: 0) {
                    SidebarDestinations(vm: vm)
                    SidebarListsView(vm: vm)
                }
            }
        } footer: {
            if let corner = vm.fleetPage.corner {
                // The Fleet corner (FleetCornerFull): with Fleet on, the footer is the Macs, and Settings is its gear.
                FleetCornerView(corner: corner, minimized: vm.fleetCornerMinimized, onPage: vm.shownDestination == .fleet,
                                focusedMac: vm.fleetPage.focusedMac, open: { vm.openFleet(mac: $0) },
                                setMinimized: { vm.fleetCornerMinimized = $0 }, settings: {
                                    vm.settingsSection = .fleet
                                    vm.showSettings = true
                                }, updateVersion: updater.availableVersion, update: { updater.checkForUpdates() })
                    .equatable()
            } else {
                let footer = vm.sidebarFooterIdentity ?? SidebarDerivation.footer
                SHSidebarFooter(name: footer.name, detail: footer.detail, settingsShortcut: "⌘,", updateVersion: updater.availableVersion,
                                settings: { vm.showSettings = true }, update: { updater.checkForUpdates() })
            }
        }
        .environment(\.shMotionPaused, !windowVisible)
        .transaction { if !windowVisible { $0.disablesAnimations = true } }
    }
}

// MARK: Destinations

/// The destinations: they never move (New thread, Designs while the tool is on, Automations).
private struct SidebarDestinations: View {
    var vm: ShepherdViewModel

    var body: some View {
        let rows = SidebarDerivation.destinations(shown: vm.shownDestination == .newThread && vm.newThread.orchestrator ? nil : vm.shownDestination, newThreadChord: vm.keybindings.display(.newAgent),
                                                  designs: vm.designToolEnabled,
                                                  automations: SidebarDerivation.automationsTrailing(
                                                    runs: vm.localAutomationRuns, statuses: vm.automationTriggerStatuses,
                                                    allPaused: vm.automationTriggersAllPaused),
                                                  forge: vm.forgeStore.sidebar?.needsYou ?? 0)
        VStack(alignment: .leading, spacing: SHSidebarMetrics.rowSpacing) {
            ForEach(rows) { row in
                SHSidebarDestination(row.title, icon: row.icon, selected: row.selected, child: row.child, trailing: row.trailing) {
                    vm.openSidebarDestination(row.target)
                }
                .equatable()
                .accessibilityLabel(SidebarDerivation.accessibilityLabel(row))
            }
        }
        .padding(.vertical, SHSidebarMetrics.destinationsPadding)
        .padding(.horizontal, AppLayout.sidebarPadding)
        // Issues & PRs' Needs you count and Pinned's pins, read once the sidebar shows.
        .task { if vm.forgeStore.sidebar == nil { await vm.forgeStore.loadSidebar() } }
    }
}

// MARK: Lists

/// The activity groups or project tree under the destinations (Settings ▸ Appearance ▸ Organize by). One
/// scroll view either way, so switching keeps the row on screen selected and scrolls it into view.
private struct SidebarListsView: View {
    var vm: ShepherdViewModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    switch vm.sidebarStyle {
                    case .activity:
                        SidebarActivityList(vm: vm) { proxy.scrollTo(AnyHashable($0)) }
                    case .projects:
                        SidebarProjectsList(vm: vm)
                    }
                }
                .padding(.horizontal, AppLayout.sidebarPadding)
                .padding(.bottom, SH.Space.m)
            }
            .scrollIndicators(.hidden)
            // Keyboard selection (⌘1–9, ⌘↑/↓) can land on a row scrolled out of view, or in a
            // closed project: open it, and scroll on the next run-loop turn, once the row exists.
            // The trigger is a counter, so selecting the same row again still scrolls back to it.
            .onChange(of: vm.sidebarRevealRequest) {
                guard let target = vm.selectedSidebarRow else { return }
                vm.openProjectHoldingSelection()
                vm.openActivitySectionHoldingSelection()
                DispatchQueue.main.async {
                    withSHAnimation(.scroll) { proxy.scrollTo(scrollID(target)) }
                }
            }
            // List-navigation moves (j/k) scroll their cursor row into view the same way.
            .onChange(of: vm.listRevealRequest) {
                guard let target = vm.listScrollTarget else { return }
                DispatchQueue.main.async {
                    withSHAnimation(.scroll) { proxy.scrollTo(scrollID(target)) }
                }
            }
        }
    }

    /// Asked once the row's section or fold is open, so it is in the list.
    private func scrollID(_ row: SidebarRowID) -> AnyHashable {
        vm.sidebarStyle == .activity ? vm.sidebarActivityItems.scrollID(of: row) : AnyHashable(row)
    }
}

/// Status groups and Designs in one flat lazy stack; folded groups retain only their header.
private struct SidebarActivityList: View {
    var vm: ShepherdViewModel
    /// Scrolls to a section's header.
    let reveal: (String) -> Void

    var body: some View {
        let drag = vm.sidebarSectionDrag
        let items = vm.sidebarActivityItems
        let shown = items.shownSections
        let order = vm.sidebarSectionOrder
        let lifted = drag.section.map(items.ids(in:)) ?? []
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                SidebarItemView(vm: vm, item: item, moves: item.section.map { .all(for: $0, shown: shown, order: order) } ?? [], drag: drag)
                    .equatable()
                    .opacity(lifted.contains(item.id) ? SHSidebarMetrics.draggedSectionOpacity : 1)
                    .shTransition(.list)
            }
        }
        // Rows arriving, leaving, and moving up animate; the key is the rows' ids, never the rows.
        .shAnimation(.list, value: items.map(\.id))
        .sidebarSectionDragArea(drag, items: items, reveal: reveal) { vm.moveSidebarSection($0, to: $1) }
    }
}

/// One element, a single view whatever it shows (a lazy stack's fast path), redrawn only when
/// its values change.
private struct SidebarItemView: View, Equatable {
    var vm: ShepherdViewModel
    let item: SidebarActivityItem
    /// A section header's moves; empty for a row, and for Needs you.
    let moves: [SidebarSectionMove]
    let drag: SidebarSectionDrag

    static func == (a: SidebarItemView, b: SidebarItemView) -> Bool {
        a.vm === b.vm && a.item == b.item && a.moves == b.moves && a.drag === b.drag
    }

    var body: some View {
        VStack(spacing: 0) {
            switch item {
            case .header(let section, let count, let collapsed):
                SHSidebarSectionHeader(section.title, count: count, isExpanded: !collapsed,
                                       attention: section == .needsYou, pulse: section == .working && count > 0,
                                       toggle: { vm.toggleActivitySection(section) },
                                       markAllSeen: section == .done ? { vm.markAllSidebarDoneSeen() } : nil,
                                       chip: section == .projects ? ("New project", { vm.showNewProject() })
                                           : section == .orchestrators && vm.orchestratorsAvailable ? ("New Orchestrator", { vm.newOrchestrator() }) : nil,
                                       namedActions: moves.accessibilityActions(vm.applySidebarSectionMove))
                    .sidebarSectionHeader(section, count: count, moves: moves, drag: drag, apply: vm.applySidebarSectionMove) {
                        vm.moveSidebarSection($0, to: $1)
                    }
            case .project(let project):
                LogicalProjectSidebarRow(vm: vm, project: project)
            case .archivedProjects(let count, let shown):
                ArchivedProjectsToggleRow(vm: vm, count: count, shown: shown)
            case .forgePin(let pin):
                SidebarForgePinRow(vm: vm, pin: pin)
            case .forgePinsProblem(let message):
                SHBanner(.failed, title: "Pins unavailable", message: message, stacked: true) {
                    Button("Refresh") { Task { await vm.forgeStore.loadSidebar() } }.buttonStyle(.sh(.secondary, size: .s))
                }
                .padding(.horizontal, SH.Space.s)
            case .automation(let automation, let expanded):
                SidebarAutomationRow(vm: vm, automation: automation, expanded: expanded)
            case .group(let group, let open):
                SidebarGroupRow(vm: vm, group: group, open: open)
            case .pastWork(let fold, let count, let lead):
                SidebarPastWork(fold, count: count) { vm.toggleRunGroup(fold.key) }
                    .contextMenu {
                        if let orchestrator = vm.orchestrator(lead) {
                            Button("Clear Past Work") { vm.clearOrchestratorPastWork(lead) }
                                .disabled(orchestrator.clearablePastWork.isEmpty)
                        }
                    }
            case .row(let row):
                let fold = row.disclosure { vm.toggleSentFold($0, parent: row.id) }
                // A run under its automation's row sits a level in (`nested`), as in the space tree.
                SHSidebarRow(row.title, leading: row.leading, selected: row.selected, dimmed: row.offline,
                             accessory: accessory(row), hasGoal: row.hasGoal, nested: row.foldedUnder != nil || row.groupMember,
                             badge: row.pullRequest, elbow: row.fleetNested, subtitle: row.displayedSubtitle,
                             fold: fold,
                             unseen: row.section == .done, context: row.context, continuesBranch: row.continuesBranch,
                             childHost: row.childHost, groupMember: row.groupMember, showsBranch: row.showsBranch)
                    .help(row.help)
                    .sidebarTapRow { vm.activateSidebarRow(row) }
                    .accessibilityLabel(row.accessibilityLabel)
                    .accessibilityValue(row.contextDescription)
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
                    .modifier(SentFoldAction(fold: fold))
                    .contextMenu { SidebarRowMenu(vm: vm, row: row) }
                    .threadDraggable(row.id)
            }
        }
    }
}

/// A thread group's row in Groups or Pinned: a tap or its chevron shows or hides its threads; its menu renames or ungroups it.
struct SidebarGroupRow: View {
    var vm: ShepherdViewModel
    let group: SidebarThreadGroup
    let open: Bool

    var body: some View {
        let toggle = { vm.toggleRunGroup(group.foldKey) }
        SHSidebarAutomationRow(group.name, word: group.word, tone: group.asking > 0 ? .attention : nil,
                               expanded: open, symbol: SHGlyph.threadGroup.symbolName, folds: "threads", toggle: toggle)
            .equatable()
            .sidebarTapRow(action: toggle)
            .accessibilityLabel("\(group.name), group, \(group.rows.count) thread\(group.rows.count == 1 ? "" : "s")" + (group.asking > 0 ? ", \(group.word)" : ""))
            .accessibilityValue(open ? "threads shown" : "threads hidden")
            .contextMenu {
                Button("Rename Group…") { vm.threadGroupNameTarget = .rename(group.group, threads: group.rows.map(\.id)) }
                Button("Ungroup") { vm.ungroupThreads(group) }
            }
    }
}

/// Add to Group ▸ and Remove from Group, on a thread the Activity lists can pin, while Thread groups is on.
struct ThreadGroupMenuItems: View {
    var vm: ShepherdViewModel
    let row: SidebarListRow

    var body: some View {
        if vm.settings.threadGroupsEnabled, row.pinnable {
            Menu("Add to Group") {
                ForEach(vm.threadGroups.filter { $0.id != row.group?.id }, id: \.id) { group in
                    Button(group.name, systemImage: SHGlyph.threadGroup.symbolName) { vm.setThreadGroup(row.id, group) }
                }
                Divider()
                Button("New Group…", systemImage: "plus") { vm.threadGroupNameTarget = .new(row.id) }
            }
            if row.group != nil {
                Button("Remove from Group") { vm.setThreadGroup(row.id, nil) }
            }
        }
    }
}

/// An active automation's row in Automations: a tap opens it on the Automations page, its chevron shows or hides its
/// run threads, and its menu acts on it where it lives (This Mac or its host).
struct SidebarAutomationRow: View {
    var vm: ShepherdViewModel
    let automation: SidebarAutomation
    let expanded: Bool?

    var body: some View {
        let key = automation.key
        let toggle = { vm.toggleRunGroup(SidebarLists.runGroupKey(key)) }
        SHSidebarAutomationRow(automation.name, word: automation.word, tone: automation.tone, unread: automation.unread,
                               selected: automation.selected && !automation.pick, expanded: expanded, toggle: toggle)
            .equatable()
            .help(automation.help)
            // A loop's waiting Pick in Needs you opens the pick.
            .sidebarTapRow { if automation.pick { vm.openLoopPick(key) } else { vm.showAutomation(key) } }
            .accessibilityLabel(automation.accessibilityLabel)
            .accessibilityValue(expanded.map { $0 ? "runs shown" : "runs hidden" } ?? "")
            .accessibilityAddTraits(automation.selected ? .isSelected : [])
            .accessibilityAction(named: expanded == true ? "Hide runs" : "Show runs") { if expanded != nil { toggle() } }
            .contextMenu {
                Button("Show in Loops", systemImage: SHGlyph.loops.symbolName) { vm.showAutomation(key) }
                if automation.project {
                    // A Project's automation changes only through its Project (a revisioned owner action).
                    if vm.projectsEnabled, key.host == PageHost.localID, let ref = vm.projectOwning(key.automation) {
                        Button("Open Project Settings") { vm.openLogicalProjectSettings(ref, tab: .automations) }
                    }
                } else {
                    Divider()
                    if automation.live {
                        Button("Stop") { vm.stopAutomation(key) }
                    } else {
                        Button("Run Now") { vm.runAutomation(key) }
                    }
                    if automation.triggered {
                        if automation.paused {
                            Button("Resume Trigger") { vm.resumeAutomationTrigger(key) }
                        } else {
                            Button("Pause Trigger") { vm.pauseAutomationTrigger(key) }
                        }
                    }
                    Divider()
                    Button("Edit…") { vm.editAutomation(key) }
                }
            }
    }
}

private extension SidebarItemView {
    /// A working thread shows nothing after its title (its section says it works), but for the
    /// ⌘-digit while ⌘ is held. Reading nothing live, its row never redraws as the agent works.
    func accessory(_ row: SidebarListRow) -> SHSidebarRow.Accessory {
        if row.fleetNested, case .reason = row.accessory { return .reason("asks you") }
        // Under its group a thread's section isn't said, so a working one keeps its activity.
        if row.section == .working, !row.isStarting, !row.fleetNested, !row.groupMember, case .local = row.id {
            if case .shortcut = row.accessory { return row.accessory }
            return .none
        }
        return row.accessory
    }
}

/// A row's context menu: every action the agent had in the old tree.
struct SidebarRowMenu: View {
    var vm: ShepherdViewModel
    let row: SidebarListRow

    var body: some View {
        switch row.id {
        case .local(let id):
            if let automation = row.automation, vm.projectOwning(automation) != nil {
                // A Project's automation is changed only through its Project (a revisioned owner action): the generic Stop, Run Now
                // and Delete here would act without the Project revision, so they are not offered.
                if vm.projectsEnabled {
                    Button("Open Project Settings") {
                        if let ref = vm.projectOwning(automation) { vm.openLogicalProjectSettings(ref, tab: .automations) }
                    }
                }
            } else if let automation = row.automation {
                // A settled run reads done and runs again, replacing it; only a live one
                // (starting included) stops.
                if row.automationLive {
                    Button("Stop") { vm.stopAutomation(automation) }
                } else {
                    Button("Run Now") { vm.runAutomationNow(automation) }
                }
                Divider()
                Button("Delete Loop…", role: .destructive) { vm.automationDeleteTarget = automation }
            } else {
                // SHComposer's agent menu: Rename… with its keys, Fork and Copy with their glyphs.
                Button("Rename…") { vm.agentRenameTarget = id }
                    .keyboardShortcut(KeybindingsStore.shared.shortcut(.renameAgent))
                AutoRenameMenuItem(vm: vm, row: row.id)
                OrchestratorMenuItems(vm: vm, row: row.id)
                PinMenuItem(vm: vm, row: row)
                ThreadGroupMenuItems(vm: vm, row: row)
                if !row.worktree { ThreadMoveMenu(vm: vm, row: row.id) }
                SpaceIconMenu(vm: vm, space: vm.agent(id: id)?.spaceID)
                FleetMoveMenuItems(vm: vm, row: row.id)
                // The same list the Agent menu and ⌘K offer (ThreadCommand).
                ForEach(ThreadCommand.allCases.filter { $0 != .delete }) { command in
                    Button(command.title, systemImage: command.symbol) { vm.perform(command, on: id) }
                }
                Divider()
                Button(row.worktree ? "Delete Worktree Agent…" : "Delete Agent…", role: .destructive) { vm.requestDeleteAgent(id) }
            }
        case .dispatch(let id):
            SidebarDispatchMenu(vm: vm, dispatch: id)
        case .design(let id):
            // DesignRecentsMenu: the card's menu with Remove from Recents.
            DesignMenuItems(menu: vm.designMenu(.local(id), context: .recents)) { vm.performDesignMenu($0, on: .local(id)) }
        case .remoteDesign(let ref):
            DesignMenuItems(menu: vm.designMenu(.remote(ref), context: .recents)) { vm.performDesignMenu($0, on: .remote(ref)) }
        case .remote(let ref):
            if row.offline {
                // Every action goes through the host, which is not connected; a pin is this
                // Mac's own, so Unpin stays.
                if row.pinnable {
                    PinMenuItem(vm: vm, row: row)
                    Divider()
                }
                Button("Host Offline") {}.disabled(true)
            } else if let (_, design) = vm.remoteDesign(drawnBy: ref) {
                let target = DesignTarget.remote(RemoteDesignRef(hostID: ref.hostID, designID: design.id))
                DesignMenuItems(menu: vm.designMenu(target, context: .recents)) { vm.performDesignMenu($0, on: target) }
            } else {
                RemoteRowMenu(vm: vm, row: row, ref: ref)
            }
        }
    }
}

/// A thread that has no Mac to run on yet, or failed before it had one: a thread's menu as far as it exists. Delete stops one that hasn't started and
/// removes one that failed; Try again is offered on a failed one only.
private struct SidebarDispatchMenu: View {
    var vm: ShepherdViewModel
    let dispatch: UUID

    var body: some View {
        if vm.fleetPage.sidebarFleet.record(dispatch)?.state == .failed {
            Button("Try again") { Task { await vm.retryDispatch(dispatch) } }
            Divider()
        }
        Button("Delete Agent", role: .destructive) { vm.deleteDispatch(dispatch) }
    }
}

/// Auto Rename, on a thread whose host can name it; off while that host is writing the name.
struct AutoRenameMenuItem: View {
    var vm: ShepherdViewModel
    let row: SidebarRowID

    var body: some View {
        if vm.canAutoRename(row) {
            let naming = vm.autoRenames.contains(row)
            Button(naming ? "Renaming…" : "Auto Rename") { vm.autoRenameThread(row) }
                .disabled(naming)
        }
    }
}

/// Pin or Unpin, named for what it does now, on a row the Activity lists mark pinnable (never an
/// automation's run, a design, or a row of the project tree).
struct PinMenuItem: View {
    var vm: ShepherdViewModel
    let target: SidebarRowID
    let pinnable: Bool
    let pinned: Bool

    init(vm: ShepherdViewModel, row: SidebarListRow) {
        self.init(vm: vm, target: row.id, pinnable: row.pinnable, pinned: row.pinned)
    }

    /// For a target with no row at hand (the Agent menu): `pinned` nil when it cannot be pinned.
    init(vm: ShepherdViewModel, target: SidebarRowID, pinned: Bool?) {
        self.init(vm: vm, target: target, pinnable: pinned != nil, pinned: pinned ?? false)
    }

    private init(vm: ShepherdViewModel, target: SidebarRowID, pinnable: Bool, pinned: Bool) {
        self.vm = vm
        self.target = target
        self.pinnable = pinnable
        self.pinned = pinned
    }

    var body: some View {
        if pinnable {
            Button(PinWords.menuTitle(pinned: pinned), systemImage: PinWords.symbol(pinned: pinned)) {
                if pinned { vm.unpinThread(target) } else { vm.pinThread(target) }
            }
        }
    }
}

/// A connected host's thread: what its row offered in the old tree.
private struct RemoteRowMenu: View {
    var vm: ShepherdViewModel
    let row: SidebarListRow
    let ref: RemoteAgentRef

    var body: some View {
        Button("Rename…") { vm.remoteRenameTarget = ref }
        AutoRenameMenuItem(vm: vm, row: row.id)
        OrchestratorMenuItems(vm: vm, row: row.id)
        PinMenuItem(vm: vm, row: row)
        ThreadGroupMenuItems(vm: vm, row: row)
        if !row.worktree, vm.remoteHosts.allConnections.first(where: { $0.id == ref.hostID })?.supportsThreadMove == true {
            ThreadMoveMenu(vm: vm, row: row.id)
        }
        SpaceIconMenu(vm: vm, host: ref.hostID, space: vm.remoteAgent(ref)?.spaceID)
        FleetMoveMenuItems(vm: vm, row: row.id)
        Divider()
        Button("Review Uncommitted Changes") { vm.openRemoteReview(ref, pullRequest: false) }
        Button("Review PR Changes") { vm.openRemoteReview(ref, pullRequest: true) }
        Button(row.worktree ? "Delete Worktree Agent…" : "Delete Agent…", role: .destructive) {
            vm.requestRemoteDelete(ref)
        }
    }
}

// MARK: Interaction

extension View {
    /// Row interaction: a tap view with button traits (a `Button` would bring an AppKit
    /// focus-ring view per row, built as each scrolls in).
    func sidebarTapRow(enabled: Bool = true, action: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .onTapGesture { if enabled { action() } }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(enabled ? .isButton : [])
            .accessibilityAction { if enabled { action() } }
    }
}
