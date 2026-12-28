import SwiftUI
import ShepherdUI
import ShepherdRemote
import ShepherdProtocol
import ShepherdSidebar

/// The sidebar on the iPad and the iPhone Duo's inner display: the Mac's sidebar (iPadSidebar, DuoOpenThread, the Mac's
/// GXThread), drawn by the same components (`SHSidebar`, `SHSidebarDestination`, `SHSidebarSectionHeader`, `SHSidebarRow`) from
/// the same rows (`SidebarDerivation.lists`, `SidebarLists.items`): New thread, Designs, Automations and Issues & PRs, then Needs
/// you and the other sections in this device's order, and the footer
/// with the Fleet line and Settings. It floats as the boards' glass card. A thread's or a Project's long press is the Mac's row menu
/// (`ThreadRowMenu`, `SidebarProjectMenu`).
struct PadSidebar: View {
    /// Sliding over the thread: the card is opaque there, since the thread shows through its glass.
    var overlays = false
    /// What the system's status bar takes at the window's top (an iPad's): the card starts at the edge under it, its buttons below it
    /// (iPadSidebar, iPadThread). Nothing on iPhone Duo's inner display.
    var topInset: CGFloat = 0
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let feed = HomeFeed.of(hosts)
        SHSidebar(topBar: PadSidebarTopBar().padding(.top, topInset)) {
            ScrollViewReader { proxy in
                ScrollView {
                    SidebarContent(reveal: { proxy.scrollTo($0) })
                }
                // Room to scroll the last row clear of the fade: a margin, so a row scrolled to clears it too.
                .contentMargins(.bottom, SHSidebarMetrics.touchListFade, for: .scrollContent)
            }
            .scrollIndicators(.hidden)
            // The list ends in the board's 28pt fade (`.gduo-sbl:after`), so a row cut by the footer's line fades out instead of poking above it.
            .mask {
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: SHSidebarMetrics.touchListFade)
                }
            }
            .refreshable {
                hosts.retryAll()
                await feed.refresh(rereadQuiet: true)
            }
        } footer: {
            SidebarFooterBar().overlay(alignment: .top) { SHHairline() }
        }
        .task { await feed.watch() }
        // The iPad board's row heights; the Duo's inner display keeps its own (DuoOpenOverview).
        .environment(\.shSidebarRoomy, navigator.hingeClosed == nil)
        .environment(\.shSidebarCard, true)
        .background(overlays ? Color.sh.bgBase : Color.clear, in: SHSidebarMetrics.touchPanelShape())
        .padding(SHSidebarMetrics.panelInset)
        // Docked, the card runs to 8pt from the display's bottom edge, under the home indicator (DuoOpenOverview, iPadSidebar); sliding over a
        // portrait screen it keeps clear of it.
        .ignoresSafeArea(.container, edges: overlays ? .top : [.top, .bottom])
    }
}

/// The 52pt top bar (the Mac's `SHSidebarTopBar`, with the touch boards' 40pt buttons): Search, More (Stop all working threads) and Hide
/// sidebar. The Duo's bar is the three icons alone, 2pt apart in the card's padding (DuoOpenThread's `.gduo-sbh`); the iPad's holds them in
/// the board's flat capsule, the card's fill over the glass with a 1pt line (iPadSidebar's `.gpad-cap`), not a glass control.
private struct PadSidebarTopBar: View {
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.shSidebarRoomy) private var roomy

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            buttons
        }
        // Inside the card's 1pt line: 8pt on the Duo, 10 on the iPad.
        .padding(.trailing, roomy ? SHSidebarMetrics.padBarTrailing : SHSidebarMetrics.panelInset + 1)
        .frame(height: SHSidebarMetrics.touchBarHeight)
    }

    @ViewBuilder private var buttons: some View {
        let row = HStack(spacing: roomy ? 0 : SH.Space.xxs) {
            Button("Search", systemImage: "magnifyingglass") { SearchHooks.open(navigator: navigator) }
            StopAllWorkingMenu()
            Button("Hide sidebar", systemImage: "sidebar.left") { withSHAnimation(.pane) { navigator.padColumns = .detailOnly } }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.shIcon(size: SHSidebarMetrics.touchBarButton, pressSize: SH.Height.touch, exact: true))
        .font(.sh(.ui))
        .imageScale(.large)
        if roomy {
            row
                .foregroundStyle(Color.sh.textPrimary)
                .padding(.horizontal, SH.Space.xxs)
                .background(Color.sh.bgRaised.opacity(SHSidebarMetrics.padBarCapsuleFill), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.sh.lineSubtle, lineWidth: 1) }
        } else {
            row.foregroundStyle(Color.sh.textSecondary)
        }
    }
}

/// One element of the sidebar's list, a single view whatever it shows (a lazy stack's fast path), redrawn only when its values change.
struct SidebarItem: View, Equatable {
    let item: SidebarActivityItem
    let forgeHosts: [ForgeItemRef: UUID]
    let done: [SidebarListRow]
    /// The iPhone's list: Needs you's header opens its screen.
    var phone = false
    /// A section header's moves; empty for a row, and for Needs you.
    let moves: [SidebarSectionMove]
    let sectionDrag: SidebarSectionDrag
    /// The row the hardware keyboard's list keys draw (SidebarContent); nil off the pad.
    var cursor: SidebarRowID? = nil
    var cursorParent: SidebarRowID?
    var listFocus: FocusState<Bool>.Binding?
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileProjects.self) private var projects
    @State private var deliveryReview: AutomationDeliveryReview?

    /// New Orchestrator: the New thread form for the first connected Mac that has them on.
    private var newOrchestrator: (title: String, action: () -> Void)? {
        hosts.hosts.first { $0.connectedClient != nil && $0.supports(RemoteProtocol.orchestratorsCapability) }.map { host in
            ("New Orchestrator", { navigator.present(.newThread(.orchestrator(host: host.id))) })
        }
    }

    static func == (a: SidebarItem, b: SidebarItem) -> Bool {
        a.item == b.item && a.moves == b.moves && a.sectionDrag === b.sectionDrag && a.forgeHosts == b.forgeHosts && a.phone == b.phone && a.cursor == b.cursor && a.cursorParent == b.cursorParent
            && (!a.item.isDoneHeader || a.done == b.done)
    }

    var body: some View {
        let sidebar = SidebarThreads.of(hosts)
        VStack(spacing: 0) {
            switch item {
            case .header(let section, let count, let collapsed):
                SHSidebarSectionHeader(section.title, count: count, isExpanded: !collapsed,
                                       attention: section == .needsYou, pulse: section == .working && count > 0,
                                       toggle: { sidebar.toggle(section) },
                                       markAllSeen: section == .done ? { sidebar.markSeen(done) } : nil,
                                       chip: section == .projects && projects.serving
                                           ? ("New project", { navigator.present(.projects(.create(host: nil))) })
                                           : section == .orchestrators ? newOrchestrator : nil,
                                       textAction: phone && section == .needsYou ? ("Answer in Needs you", { navigator.open(.home(.needsYou)) }) : nil,
                                       namedActions: moves.accessibilityActions(sidebar.apply))
                    .sidebarSectionHeader(section, count: count, moves: moves, drag: sectionDrag, apply: sidebar.apply) { sidebar.moveSection($0, to: $1) }
            case .project(let project):
                Button { navigator.open(.projects(.project(project.ref))) } label: {
                    SHLeadProjectRow(project.name, selected: project.selected, summary: project.summary, needsYou: project.needsYou, archived: project.archived)
                        .equatable()
                }
                .buttonStyle(.plain)
                .accessibilityLabel([project.name, "project", project.archived ? "archived" : project.summary].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAddTraits(project.selected ? .isSelected : [])
                .contextMenu { SidebarProjectMenu(ref: project.ref) }
            case .archivedProjects(let count, let shown):
                let title = shown ? "Hide archived" : "Show archived (\(count))"
                Button { sidebar.showsArchivedProjects.toggle() } label: { SHLeadArchivedToggleRow(title).equatable() }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
            case .forgePin(let pin):
                forgePin(pin)
            case .forgePinsProblem(let message):
                SHBanner(.failed, title: "Pins unavailable", message: message, stacked: true) {
                    Button("Refresh") { Task { await ForgeStore.of(hosts).loadSidebars() } }.buttonStyle(.sh(.secondary))
                }
                .padding(.horizontal, SH.Space.s)
            case .automation(let automation, let expanded):
                automationRow(automation, expanded: expanded)
            case .group(let group, let open):
                groupRow(group, open: open)
            case .pastWork(let fold, let count, _):
                SidebarPastWork(fold, count: count) { sidebar.toggleFold(fold.key) }
            case .row(let row):
                threadRow(row)
                // Once, under Needs you: its row in its group, or under the thread that started it, says only that it waits.
                if phone, row.section == .needsYou, !row.groupMember, !row.fleetNested, case .remote(let ref) = row.id {
                    HomeAnswer(ref: FleetRef(host: ref.hostID, agent: ref.agentID))
                }
            }
        }
    }

    // MARK: Rows

    private func threadRow(_ row: SidebarListRow) -> some View {
        let sidebar = SidebarThreads.of(hosts)
        let fold = navigator.padList.disclosure(row, cursorParent: cursorParent, toggle: sidebar.toggleFold)
        return Button {
            navigator.padList.activate(row, select: {
                PadSidebarRowMenu.open(row, hosts: hosts, navigator: navigator)
            }, toggle: sidebar.toggleFold)
            // A repeat tap can leave engagement unchanged after the composer took focus.
            if row.selected, !phone { listFocus?.wrappedValue = true }
        } label: {
            SHSidebarRow(row.title, leading: row.leading, selected: row.selected || cursor == row.id, dimmed: row.offline, accessory: row.accessory,
                         hasGoal: row.hasGoal, nested: row.foldedUnder != nil || row.groupMember, badge: row.pullRequest, elbow: row.fleetNested,
                         subtitle: row.displayedSubtitle, fold: fold, unseen: row.section == .done, context: row.context, continuesBranch: row.continuesBranch,
                         childHost: row.childHost, groupMember: row.groupMember, showsBranch: row.showsBranch)
                .equatable()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.contextDescription)
        .accessibilityAddTraits(row.selected || cursor == row.id ? .isSelected : [])
        .modifier(SentFoldAction(fold: fold))
        .accessibilityActions {
            if phone, let thread = row.threadRef { ThreadRowAccessibilityActions(thread: thread, hosts: hosts, navigator: navigator) }
        }
        .contextMenu { PadSidebarRowMenu(row: row) }
    }

    private func automationRow(_ automation: SidebarAutomation, expanded: Bool?) -> some View {
        let key = automation.key
        let toggle = { SidebarThreads.of(hosts).toggleFold(SidebarLists.runGroupKey(key)) }
        // A loop's waiting Pick in Needs you opens the pick.
        return Button { automation.pick ? AutomationsHooks.openPick(key, navigator: navigator) : AutomationsHooks.open(key, navigator: navigator) } label: {
            SHSidebarAutomationRow(automation.name, word: automation.word, tone: automation.tone, unread: automation.unread,
                                   selected: automation.selected && !automation.pick, expanded: expanded, toggle: toggle)
                .equatable()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(automation.accessibilityLabel)
        .accessibilityValue(expanded.map { $0 ? "runs shown" : "runs hidden" } ?? "")
        .accessibilityAddTraits(automation.selected ? .isSelected : [])
        .accessibilityAction(named: expanded == true ? "Hide runs" : "Show runs") { if expanded != nil { toggle() } }
        .contextMenu { AutomationKeyMenu(key: key, ask: { deliveryReview = $0 }) }
        .deliveryReview($deliveryReview, key: key, store: AutomationsStore.of(hosts))
    }

    /// A thread group's row (Thread groups): a tap or its chevron shows or hides its threads; its long press renames or ungroups it.
    private func groupRow(_ group: SidebarThreadGroup, open: Bool) -> some View {
        let toggle = { SidebarThreads.of(hosts).toggleFold(group.foldKey) }
        let threads = group.rows.compactMap(\.threadRef)
        return Button(action: toggle) {
            SHSidebarAutomationRow(group.name, word: group.word, tone: group.asking > 0 ? .attention : nil,
                                   expanded: open, symbol: SHGlyph.threadGroup.symbolName, folds: "threads", toggle: toggle)
                .equatable()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(group.name), group, \(group.rows.count) thread\(group.rows.count == 1 ? "" : "s")" + (group.asking > 0 ? ", \(group.word)" : ""))
        .accessibilityValue(open ? "threads shown" : "threads hidden")
        .contextMenu {
            Button("Rename Group…", systemImage: "pencil") { navigator.present(.search(.nameGroup(threads: threads, group: group.group))) }
            Button("Ungroup", systemImage: "rectangle.stack.badge.minus") {
                let hosts = hosts
                AgentActions.run("Couldn’t ungroup the threads", navigator: navigator) {
                    for ref in threads { try await AgentActions.setGroup(ref, nil, hosts: hosts) }
                }
            }
        }
    }

    private func forgePin(_ pin: SidebarForgePin) -> some View {
        let store = ForgeStore.of(hosts)
        let host = forgeHosts[pin.ref]
        return Button {
            if let host { ForgeHooks.open(ForgeItemKey(host: host, ref: pin.ref), store: store, navigator: navigator) }
        } label: {
            SHSidebarRow(pin.title, leading: .glyph(ForgeSymbol.kind(pin.ref.kind), attention: pin.tagTone == .attention),
                         accessory: .text(pin.tag, tone: pin.tagTone?.agentState))
                .equatable()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(pin.title), \(pin.place), \(pin.tag)")
        .contextMenu {
            if let host {
                Button("Unpin", systemImage: SHGlyph.pin.symbolName) {
                    Task { await store.setPinned(ForgeItemKey(host: host, ref: pin.ref), title: pin.title, pinned: false) }
                }
            }
        }
    }
}

extension SidebarActivityItem {
    /// The thread the element draws, if it is a thread's row.
    var threadRef: AgentRef? {
        if case .row(let row) = self { row.threadRef } else { nil }
    }

    fileprivate var isDoneHeader: Bool {
        if case .header(.done, _, _) = self { true } else { false }
    }
}

/// A row's long press: a thread's is the Mac's row menu, a design's opens it in a new window.
struct PadSidebarRowMenu: View {
    let row: SidebarListRow
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        if row.section == .designs {
            if let design = Self.design(row.id, hosts: hosts) { PadDesignWindowButton(design: design) }
        } else if case .remote(let ref) = row.id {
            ThreadRowMenu(thread: AgentRef(host: ref.hostID, agent: ref.agentID))
        }
    }

    /// A row's tap: its design, or its thread.
    static func open(_ row: SidebarListRow, hosts: MobileHosts, navigator: MobileNavigator) {
        if row.section == .designs, let design = design(row.id, hosts: hosts) {
            PadDesignHooks.open(design, navigator: navigator)
            return
        }
        switch row.id {
        case .remote(let ref): navigator.open(.thread(AgentRef(host: ref.hostID, agent: ref.agentID)))
        case .remoteDesign(let ref): PadDesignHooks.open(PadDesignRef(host: ref.hostID, design: ref.designID), navigator: navigator)
        case .local, .design, .dispatch: break
        }
    }

    /// The design a Designs row draws: its agent's design, or the design itself where its agent is gone.
    static func design(_ id: SidebarRowID, hosts: MobileHosts) -> PadDesignRef? {
        switch id {
        case .remote(let ref):
            hosts.host(ref.hostID)?.agent(ref.agentID)?.designID.map { PadDesignRef(host: ref.hostID, design: $0) }
        case .remoteDesign(let ref): PadDesignRef(host: ref.hostID, design: ref.designID)
        case .local, .design, .dispatch: nil
        }
    }
}

/// A Project row's long press: the Mac's row menu (Open, Project settings…, Pause or Resume, Archive or Unarchive), offered as the
/// Project's own screen offers them. Delete is on Project settings, behind its confirmation.
private struct SidebarProjectMenu: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        Button("Open", systemImage: "square.stack.3d.up") { navigator.open(.projects(.project(ref))) }
        Button("Project settings", systemImage: "gearshape") { navigator.open(.projects(.settings(ref))) }
        if let project = projects.model.project(ref) {
            let paused = project.paused && project.pausedByPerson
            let editable = projects.canEdit(ref)
            Divider()
            if project.archived {
                if projects.canArchive(ref) {
                    Button("Unarchive", systemImage: "tray.and.arrow.up") { Task { _ = await projects.model.setArchived(ref, false) } }
                        .disabled(!editable)
                }
            } else {
                // Two fixed items rather than one whose symbol follows the state (DesignRules › symbol-rename-under-animation).
                if paused {
                    Button("Resume", systemImage: "play") { Task { _ = await projects.model.setPaused(ref, false) } }
                        .disabled(!editable || project.interruptPending)
                } else {
                    Button("Pause", systemImage: "pause") { Task { _ = await projects.model.setPaused(ref, true) } }
                        .disabled(!editable)
                }
                if projects.canArchive(ref) {
                    Button("Archive", systemImage: "archivebox") { Task { _ = await projects.model.setArchived(ref, true) } }
                        .disabled(!editable)
                }
            }
        }
    }
}

/// A pinned pull request or issue, as the Mac's Pinned draws it, with the host each is on.
extension ForgeStore {
    var sidebarPins: (pins: [SidebarForgePin], hosts: [ForgeItemRef: UUID]) {
        var lookup: [ForgeItemRef: UUID] = [:]
        let items = sidebars.flatMap { host, sidebar in sidebar.pins.map { (host: host, item: $0) } }
            .sorted { $0.item.pin.pinnedAt > $1.item.pin.pinnedAt }
        let pins = items.map { entry in
            lookup[entry.item.pin.ref] = lookup[entry.item.pin.ref] ?? entry.host
            return SidebarForgePin(entry.item, viewer: viewers[entry.host])
        }
        return (pins, lookup)
    }
}

/// Show sidebar, while the card is away (DuoOpenSidePane, iPadThread): a screen at the detail's root offers it, in its bar or by its title.
/// The split view's own was dropped with the split view (it left an empty column behind the card).
struct PadSidebarButton: View {
    /// A bar's item, which the bar styles; else a glass circle by the title.
    var inBar = false
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if inBar {
            Button("Show sidebar", systemImage: "sidebar.left", action: show)
                .tint(Color.sh.textPrimary)
        } else {
            // The board's 40pt circle (DuoOpenSidePane): the glass is the label's own, since a `.glass` button sizes it to the glyph.
            Button(action: show) {
                Image(systemName: "sidebar.left")
                    .foregroundStyle(Color.sh.textPrimary)
                    .frame(width: MobileLayout.padHeaderButton, height: MobileLayout.padHeaderButton)
                    .glassEffect(.regular.interactive(), in: Circle())
                    // The touch target reaches past the circle.
                    .contentShape(Rectangle().inset(by: (MobileLayout.padHeaderButton - SH.Height.touch) / 2))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show sidebar")
            // The circle does not grow with the text, so the glyph stops where a bar's would.
            .shBarTitleType()
        }
    }

    private func show() {
        withSHAnimation(.pane) { navigator.padColumns = .all }
    }
}
