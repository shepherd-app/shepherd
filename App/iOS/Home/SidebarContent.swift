import SwiftUI
import ShepherdUI
import ShepherdRemote
import ShepherdProtocol
import ShepherdSidebar

/// The Mac sidebar's destinations and lists, drawn once for every touch layout: the iPad's and the iPhone Duo's inner-display card
/// (`PadSidebar`) and the iPhone's Home (`HomeScreen`, which has no card). The same components (`SHSidebarDestination`, `SHSidebarSectionHeader`,
/// `SHSidebarRow`) draw the same rows from the Mac's own derivation (`SidebarDerivation.destinations`, `SidebarDerivation.lists`,
/// `SidebarLists.items`): New thread, Designs, Automations and Issues & PRs, then Needs you and under it the other sections in this device's
/// order (`SidebarSectionOrder`), which holding and dragging a header changes.
/// `phone` adds what only the iPhone's list has: the Review queue row, Needs you's way to its screen, and the thread rows' swipes
/// (`ThreadRowSwipes`).
struct SidebarContent: View {
    var phone = false
    /// Scrolls the list to an item, by the least distance: the hardware keyboard's cursor, and a header a drag rests beside.
    var reveal: ((AnyHashable) -> Void)?
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileProjects.self) private var projects
    @Environment(\.shSidebarRoomy) private var roomy
    @Environment(\.shSidebarCard) private var card
    /// Hardware-keyboard list focus (pad only): the container takes focus while the navigator
    /// says the list is engaged, so plain keys reach onKeyPress and a focused text field (the
    /// composer, search) keeps them instead.
    @FocusState private var listFocused: Bool
    @State private var menuRow: SidebarListRow?
    @State private var sectionDrag = SidebarSectionDrag()

    var body: some View {
        // The iPad's rows sit further in than the Duo's (iPadSidebar: 282pt of the card's 304), and the card's line is inside both; the phone's
        // list has no card.
        let inset = card ? (roomy ? SHSidebarMetrics.padListInset : SHSidebarMetrics.touchCardListInset) : SHSidebarMetrics.listInset
        let sidebar = SidebarThreads.of(hosts)
        let designs = PadDesigns.of(hosts)
        let automations = AutomationsStore.of(hosts)
        let forgeShown = ForgeEntry.available(hosts)
        let forge = ForgeStore.of(hosts)
        // The iPhone's list sits under the screens pushed over it, so it marks nothing.
        let pad = navigator.layout == .pad
        let pushed = pad ? navigator.padPath.last : nil
        let pins = forgeShown ? forge.sidebarPins : (pins: [], hosts: [:])
        let shownProject = pushed?.projectRef
        let listing = sidebar.listing(.init(
            selected: pad ? navigator.selectedThread.map { .remote(RemoteAgentRef(hostID: $0.host, agentID: $0.agent)) } : nil,
            designs: designs.available,
            threadGroups: hosts.hosts.contains { $0.supports(RemoteProtocol.threadGroupsCapability) },
            projects: projects.rows.compactMap { row in
                guard let project = projects.model.project(row.ref), let page = projects.pages[row.ref] else { return nil }
                return SidebarLogicalProject(ref: row.ref, project: project, page: page, hostName: row.owner, selected: row.ref == shownProject)
            },
            showsProjects: projects.isShown,
            showsOrchestrators: hosts.hosts.contains { $0.supports(RemoteProtocol.orchestratorsCapability) },
            archivedProjectsShown: sidebar.showsArchivedProjects,
            forgePins: pins.pins, forgePinsProblem: forgeShown ? forge.pinsProblems.first?.message : nil,
            unreadRuns: automations.unreadRuns, unreadRunCounts: automations.unreadRunCounts,
            triggerStatuses: automations.triggerStatuses, loopCycles: automations.loopCycles))
        let shown: MainDestination? = pushed?.isPadDesign == true ? .designs : pushed == .home(.automations) || pushed?.isAutomations == true ? .automations
            : pushed?.isForge == true ? .forge : pushed == .home(.usage) ? .usage : nil
        // The chord shows while a hardware keyboard is attached, as the Mac's does.
        let destinations = SidebarDerivation.destinations(
            shown: shown, newThreadChord: HardwareKeyboard.shared.attached ? MobileShortcut.newThread.display : "", designs: designs.available,
            automations: SidebarDerivation.automationsTrailing(unread: automations.unreadRuns.count, statuses: automations.triggerStatuses.values,
                                                               allPaused: !automations.allPaused.isEmpty && automations.allPaused.values.allSatisfy { $0 }),
            forge: forgeShown ? forge.needsYou : 0)
            // The phone's bar has New thread, and Designs and Loops are its tabs. A tab can't say a loop is paused, so that row stays.
            .filter { row in
                if !phone || row.target == .page(.forge) { return true }
                if case .alert = row.trailing { return true }
                return false
            }
        let review = phone ? HomeFeed.of(hosts).supervisionQueues.review.count : 0
        let shownSections = listing.items.shownSections
        let lifted = sectionDrag.section.map(listing.items.ids(in:)) ?? []
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: SHSidebarMetrics.rowSpacing) {
                if !phone {
                    // The way back to the overview once a thread is selected: the detail shows it only while nothing is.
                    SHSidebarDestination("Overview", icon: .symbol("house"), selected: navigator.showsOverview) { navigator.openOverview() }
                        .equatable()
                }
                ForEach(destinations) { row in
                    SHSidebarDestination(row.title, icon: row.icon, selected: row.selected, child: row.child, trailing: row.trailing) {
                        open(row)
                    }
                    .equatable()
                    .accessibilityLabel(SidebarDerivation.accessibilityLabel(row))
                }
                if review > 0 {
                    SHSidebarDestination("Review queue", icon: .symbol(SHGlyph.reviewQueue.symbolName), trailing: .count(review)) {
                        navigator.openReviewQueue(hosts: hosts)
                    }
                    .equatable()
                    .accessibilityLabel("Review queue, \(review) to review")
                }
            }
            .padding(.vertical, SHSidebarMetrics.destinationsPadding)
            .padding(.horizontal, inset)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(listing.items.enumerated(), id: \.element.id) { index, item in
                    SidebarItem(item: item, forgeHosts: pins.hosts, done: listing.done, phone: phone,
                                moves: item.section.map { .all(for: $0, shown: shownSections, order: listing.order) } ?? [], sectionDrag: sectionDrag,
                                cursor: phone ? nil : navigator.padListCursor, listFocus: phone ? nil : $listFocused)
                        .equatable()
                        .background {
                            if phone, listing.isThread(at: index) {
                                let top = listing.isThread(at: index - 1) ? 0 : SH.Radius.xxl
                                let bottom = listing.isThread(at: index + 1) ? 0 : SH.Radius.xxl
                                UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                                       bottomTrailingRadius: bottom, topTrailingRadius: top)
                                    .fill(Color.sh.bgRaised)
                                    .overlay(alignment: .top) {
                                        if top == 0, case .row(let row) = item {
                                            Divider().padding(.leading, SH.Space.xl + (row.fleetNested || row.groupMember ? SHSidebarMetrics.branchIndent : 0))
                                        }
                                    }
                            }
                        }
                        // Outside the card's fill, so it slides with its row; inside the card's gutter, so the actions end at its edge.
                        .modifier(ThreadRowSwipes(thread: phone ? item.threadRef : nil))
                        .padding(.horizontal, phone && listing.isThread(at: index) ? SH.Space.m : 0)
                        .opacity(lifted.contains(item.id) ? SHSidebarMetrics.draggedSectionOpacity : 1)
                }
            }
            .shAnimation(.list, value: listing.order)
            .padding(.horizontal, inset)
            .padding(.bottom, SH.Space.m)
        }
        // The destinations are in it too, so a finger a little above the first header still drops on it.
        .sidebarSectionDragArea(sectionDrag, items: listing.items, reveal: { reveal?(AnyHashable($0)) }) { sidebar.moveSection($0, to: $1) }
        // Automations' unread dots and paused triggers, read while their rows show; a loop's cycle too, so its step and a
        // waiting Pick show here.
        .task(id: listing.items.contains { if case .automation = $0 { true } else { false } }) { await automations.watch() }
        .task(id: forge.sessionsKey) { if forgeShown { await forge.loadRepos() } }
        // Single-key list navigation (pad): engaged by a row tap, answered only while this
        // container holds focus — a focused composer, search field or presented screen keeps
        // every plain key (ListNavigation's gate, as on the Mac).
        .focusable(!phone)
        .focused($listFocused)
        .onChange(of: listFocused) { _, focused in
            if !focused, navigator.padListEngaged { navigator.padListEngaged = false }
        }
        .onChange(of: navigator.padListEngaged) { _, engaged in
            if engaged != listFocused { listFocused = engaged && !phone }
        }
        .onKeyPress { press in handleListKeyPress(press, items: listing.items) }
        // The card coming back (slide-over, a pushed screen closing) re-engages the list on
        // its remembered cursor, as ProjectTaskList does.
        .onAppear { if navigator.padListCursor != nil { navigator.padListEngaged = true } }
        .sheet(item: $menuRow) { row in
            VStack(alignment: .leading, spacing: SH.Space.m) {
                Text(row.title)
                    .font(.sh(.title))
                    .foregroundStyle(Color.sh.textPrimary)
                if case .remote(let ref) = row.id {
                    ThreadRowMenu(thread: AgentRef(host: ref.hostID, agent: ref.agentID))
                }
                Button("Done") { menuRow = nil }
                    .buttonStyle(.sh(.secondary))
            }
            .padding(SH.Space.l)
            .presentationDetents([.medium])
        }
    }

    // MARK: List keys

    private func handleListKeyPress(_ press: KeyPress, items: [SidebarActivityItem]) -> KeyPress.Result {
        guard !phone, let key = press.listKey else { return .ignored }
        let rows = items.compactMap { item -> SidebarListRow? in
            if case .row(let row) = item { return row }
            return nil
        }
        guard let action = ListNavigation.action(
            keyCode: key.code, characters: key.chars,
            command: press.modifiers.contains(.command), shift: press.modifiers.contains(.shift),
            option: press.modifiers.contains(.option), control: press.modifiers.contains(.control),
            focus: .init(modalPresented: navigator.presented != nil, listEngaged: navigator.padListEngaged,
                         threadVisible: navigator.selectedThread != nil, listAvailable: true)
        ) else { return .ignored }
        performListAction(action, rows: rows, items: items)
        return .handled
    }

    private func performListAction(_ action: ListNavigation.Action, rows: [SidebarListRow], items: [SidebarActivityItem]) {
        switch action {
        case .returnToList:
            navigator.padListEngaged = false
        case .moveNext:
            movePadCursor(1, rows: rows, items: items)
        case .movePrevious:
            movePadCursor(-1, rows: rows, items: items)
        case .open:
            guard let row = padCursorRow(rows) else { return }
            navigator.padListEngaged = false
            openPadRow(row)
        case .focusFilter:
            navigator.padListEngaged = false
            SearchHooks.open(navigator: navigator)
        case .archive, .archiveConfirm:
            // The delete confirm (`SearchRoute.delete`) asks either way; x and \u232b alike.
            if let ref = padCursorThread(rows) { navigator.present(.search(.delete(ref))) }
        case .rename:
            if let ref = padCursorThread(rows) { navigator.present(.search(.rename(ref))) }
        case .pin:
            if let ref = padCursorThread(rows) { SidebarThreads.of(hosts).togglePin(ref) }
        case .contextMenu:
            if let row = padCursorRow(rows) { menuRow = row }
        }
    }

    /// The row the keys draw: the cursor's, else the open thread's row.
    private func padCursorRow(_ rows: [SidebarListRow]) -> SidebarListRow? {
        if let cursor = navigator.padListCursor, let row = rows.first(where: { $0.id == cursor }) { return row }
        guard let selected = navigator.selectedThread else { return rows.first }
        let selectedID = SidebarRowID.remote(RemoteAgentRef(hostID: selected.host, agentID: selected.agent))
        return rows.first { $0.id == selectedID } ?? rows.first
    }

    private func padCursorThread(_ rows: [SidebarListRow]) -> AgentRef? {
        guard let row = padCursorRow(rows), row.section != .designs,
              case .remote(let ref) = row.id else { return nil }
        return AgentRef(host: ref.hostID, agent: ref.agentID)
    }

    private func movePadCursor(_ delta: Int, rows: [SidebarListRow], items: [SidebarActivityItem]) {
        let ids = rows.map(\.id)
        let current = padCursorRow(rows).flatMap { row in ids.firstIndex(of: row.id) }
        guard let next = ListNavigation.movedIndex(count: ids.count, current: current, delta: delta) else { return }
        navigator.padListCursor = ids[next]
        navigator.padListEngaged = true
        // Not animated: a held key moves faster than a scroll settles.
        reveal?(items.scrollID(of: ids[next]))
    }

    /// A cursor row opens as its tap would (`SidebarItem.open`).
    private func openPadRow(_ row: SidebarListRow) {
        if row.section == .designs, let design = padDesignRef(row) {
            PadDesignHooks.open(design, navigator: navigator)
            return
        }
        switch row.id {
        case .remote(let ref): navigator.open(.thread(AgentRef(host: ref.hostID, agent: ref.agentID)))
        case .remoteDesign(let ref): PadDesignHooks.open(PadDesignRef(host: ref.hostID, design: ref.designID), navigator: navigator)
        case .local, .design, .dispatch: break
        }
    }

    private func padDesignRef(_ row: SidebarListRow) -> PadDesignRef? {
        switch row.id {
        case .remote(let ref):
            hosts.host(ref.hostID)?.agent(ref.agentID)?.designID.map { PadDesignRef(host: ref.hostID, design: $0) }
        case .remoteDesign(let ref): PadDesignRef(host: ref.hostID, design: ref.designID)
        case .local, .design, .dispatch: nil
        }
    }

    private func open(_ row: SidebarDerivation.Destination) {
        guard case .page(let page) = row.target else { return }
        switch page {
        case .newThread: NewThreadHooks.open(navigator: navigator)
        case .designs: PadDesignHooks.openList(navigator: navigator)
        case .automations: navigator.open(.home(.automations))
        case .forge: navigator.open(.forge(.list))
        case .usage: navigator.open(.home(.usage))
        default: break
        }
    }
}

/// The sidebar's footer, the same on every layout: the Fleet line (it opens Fleet) and Settings.
struct SidebarFooterBar: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let settings = SettingsStore.of(hosts)
        let fleetRows = settings.fleetRows
        SHSidebarFooter(name: "", detail: fleetRows.isEmpty ? "" : "Fleet · \(FleetDeviceList.footerDetail(fleetRows))",
                        openDetail: { navigator.open(.settings(.fleet)) },
                        settings: { navigator.open(.settings(.root)) })
            .equatable()
            // The Fleet line's "1 asleep", read every so often while a Mac serves the fleet (the Fleet screen reads faster).
            .task(id: settings.showsFleet) {
                guard settings.showsFleet else { return }
                while !Task.isCancelled {
                    await settings.fleet.refresh(settings.hosts)
                    try? await Task.sleep(for: .seconds(MobileLayout.fleetFooterPoll))
                }
            }
    }
}
