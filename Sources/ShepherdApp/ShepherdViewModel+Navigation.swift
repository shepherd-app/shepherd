import ShepherdSessions
import Foundation
import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdSidebar

extension ShepherdViewModel {
    // MARK: Lookups

    var selectedSpace: Space? {
        state.spaces.first { $0.id == selectedSpaceID }
    }

    var selectedAgent: Agent? {
        guard let id = selectedAgentID else { return nil }
        return agent(id: id)
    }

    /// The agent by ID through `agentIndex`, rebuilt when the index no longer names its position (agents added,
    /// removed or reordered since it was built). A status report moves none, so lookups stay one dictionary hit.
    func indexedAgent(_ id: AgentID) -> Agent? {
        if let position = agentIndex[id], state.agents.indices.contains(position), state.agents[position].id == id {
            return state.agents[position]
        }
        var rebuilt: [AgentID: Int] = [:]
        rebuilt.reserveCapacity(state.agents.count)
        for position in state.agents.indices {
            let agentID = state.agents[position].id
            if rebuilt[agentID] == nil { rebuilt[agentID] = position }
        }
        agentIndex = rebuilt
        guard let position = agentIndex[id], state.agents.indices.contains(position) else { return nil }
        return state.agents[position]
    }

    /// Spaces the user sees: everything except the reserved hidden automations space (whose
    /// agents are automation runs). They are the New thread page's projects.
    var visibleSpaces: [Space] {
        state.spaces.filter { !$0.hidden }
    }

    /// Whether `space` is a git checkout, from a probe made once per change of the space list.
    func spaceIsRepo(_ space: Space) -> Bool {
        spaceRepoFlags[space.id] ?? GitWorktree.isRepo(space.path)
    }

    /// Whether each visible space is a git checkout, probed once per change of the space list.
    var spaceRepoFlags: [SpaceID: Bool] {
        let spaces = visibleSpaces
        if let cached = repoBySpace, cached.spaces == spaces { return cached.repos }
        let repos = Dictionary(spaces.map { ($0.id, GitWorktree.isRepo($0.path)) }) { first, _ in first }
        repoBySpace = (spaces, repos)
        return repos
    }

    func agent(id: AgentID?) -> Agent? {
        guard let id else { return nil }
        return indexedAgent(id)
    }

    // MARK: Sidebar lists

    /// The activity groups' inputs, including remote hosts and completion generations.
    var sidebarSource: SidebarSource {
        var source = derivedSidebarSource
        if !closingThreads.isEmpty {
            source.local.agents.removeAll { closingThreads.contains(.local($0.id)) }
            for i in source.hosts.indices {
                let host = source.hosts[i].id
                source.hosts[i].state.agents.removeAll { closingThreads.contains(.remote(.init(hostID: host, agentID: $0.id))) }
            }
        }
        source = applyingPendingRenames(to: source)
        return sidebarSourceAdjust?(source) ?? source
    }

    private var derivedSidebarSource: SidebarSource {
        var source = SidebarSource(
            local: sidebarLocalPresentation.presentationState(state, liveParents: liveChildParents), localFleetID: thisFleetID,
            openingTurns: sidebarOpeningTurns, completions: sidebarCompletions.records, failedTurns: failedTurns, cannotStart: cannotStart,
            stoppedUnexpectedly: stoppedUnexpectedly,
            notSignedIn: Set(notSignedIn.keys), statusSince: statusSince,
            openRuns: openAutomationRuns,
            unreadRuns: Set(localAutomationRuns.values.joined().filter(\.unread).compactMap(\.agentID)),
            pausedAutomations: Set(automationTriggerStatuses.filter { automationTriggersAllPaused || $0.value.state == .paused }.keys),
            triggerStatuses: automationTriggersByKey, triggersAllPaused: automationTriggersAllPaused,
            unreadRunCounts: automationRunsByKey.compactMapValues { runs in
                let unread = runs.count(where: \.unread)
                return unread > 0 ? unread : nil
            },
            hostRuns: remoteAutomationRuns.compactMapValues(\.last),
            hosts: presentedSidebarHosts, designs: designToolEnabled, missingSpaces: missingSpaces, pullRequests: sidebarPullRequests,
            fleet: sidebarFleet)
        source.loopCycles = loopRecords.compactMapValues(\.latest)
        source.threadGroups = settings.threadGroupsEnabled
        return source
    }

    /// The connected hosts as the sidebar reads them, each state derived again only when it or its parents at work changed.
    private var presentedSidebarHosts: [SidebarSource.Host] {
        let connections = remoteHosts.connections
        let hosts = connections.map { connection in
            SidebarSource.Host(id: connection.id, name: connection.config.name,
                state: sidebarHostPresentation[connection.id, default: SidebarPresentationSlot()]
                    .presentationState(connection.state, liveParents: connection.liveParents),
                offline: connection.phase != .connected, fleetID: connection.fleetID)
        }
        if sidebarHostPresentation.count > hosts.count {
            let live = Set(hosts.map(\.id))
            sidebarHostPresentation = sidebarHostPresentation.filter { live.contains($0.key) }
        }
        return hosts
    }

    /// What the sidebar reads of the dispatches this Mac sent, less the failures the person dismissed.
    private var sidebarFleet: SidebarFleet {
        var fleet = fleetPage.sidebarFleet
        fleet.dismissed = dismissedDispatches
        return fleet
    }

    /// Activity groups, derived again only when their inputs change.
    var sidebarLists: SidebarLists {
        let source = sidebarSource
        let pins = sidebarPins
        let seen = sidebarSeenCompletions
        if let cached = sidebarListsCache, cached.source == source, cached.pins == pins, cached.seen == seen, cached.lists.order == sidebarSectionOrder { return cached.lists }
        var lists = SidebarDerivation.lists(source, pins: pins, seen: seen)
        lists.order = sidebarSectionOrder
        sidebarListsCache = (source, pins, seen, lists)
        return lists
    }

    /// The lists as the sidebar draws them: the row on screen marked, and ⌘-digits while ⌘ is
    /// held.
    var presentedSidebarLists: SidebarLists {
        // While the list holds keyboard focus, its cursor row is the one drawn selected.
        sidebarLists.presented(selected: listFocused ? (listCursorRow ?? selectedSidebarRow) : selectedSidebarRow, shortcuts: showAgentShortcutBadges,
                               collapsed: collapsedActivitySections, openFolds: collapsedProjects)
    }

    /// The row whose thread is on screen; none while a page is.
    var selectedSidebarRow: SidebarRowID? {
        guard shownDestination == nil else { return nil }
        if let remote = selectedRemoteAgent { return .remote(remote) }
        // A design's agent has no row: its design's is the one on screen.
        if let design = design(drawnBy: selectedAgent) { return .design(design.id) }
        return selectedAgentID.map { .local($0) }
    }

    /// This Mac's agents in sidebar group order: the
    /// order their pi starts in, and the palette's.
    var localRecentsOrder: [AgentID] {
        sidebarLists.all.compactMap { row in
            if case .local(let id) = row.id { return id }
            return nil
        }
    }

    /// The agent a launch shows: the first of This Mac's that needs you, else the most recently
    /// active, pinned or not.
    var launchAgentID: AgentID? {
        sidebarLists.activity.lazy.compactMap { row -> AgentID? in
            if case .local(let id) = row.id { return id }
            return nil
        }.first
    }

    // MARK: Destinations

    /// The page the main column shows: the one picked, else New thread when no thread is on
    /// screen (nothing selected, or nothing left to select).
    var shownDestination: MainDestination? {
        // A page whose experiment is off is not shown; what was under it shows instead.
        if let destination, projectsEnabled || !isProjectDestination { return destination }
        guard selectedRemoteAgent == nil else { return nil }
        return activeTabID == nil ? .newThread : nil
    }

    /// A destination row: its page (a remote thread on screen leaves it).
    func openSidebarDestination(_ target: SidebarDerivation.Destination.Target) {
        switch target {
        case .page(.forge): openForge()
        case .page(.automations):
            // Loops in the nav goes back to the list from a loop's page.
            loopPage = nil
            openDestination(.automations)
        case .page(let page): openDestination(page)
        }
    }

    /// Shows a page in the main column. The thread it covers stays mounted and hidden, as when
    /// switching agents.
    func openDestination(_ page: MainDestination) {
        // The Design tool's pages exist only while its experiment is on.
        if page == .designs || page == .newDesign || page == .designSystem, !designToolEnabled { return }
        // New thread opens in the project of the thread on screen, remote ones included.
        if page == .newThread { newThread.orchestrator = false; newThread.prepare(for: self) }
        // A project's page needs one picked; `openLogicalProject` sets it before this runs.
        if page == .project, selectedLogicalProject == nil || !projectsEnabled { return }
        leaveSidebarList()
        if selectedRemoteAgent != nil {
            remoteInspectingAgent = nil
            selectedRemoteAgent = nil
        }
        if destination != page { destination = page }
    }

    /// ⌘N, the first destination: the New thread page, ready to type into.
    func openNewThread(in spaceID: SpaceID? = nil, hostID: UUID? = nil) {
        openDestination(.newThread)
        if let spaceID { newThread.choose(host: hostID, space: spaceID, vm: self) }
        newThread.focusRequest += 1
    }

    // MARK: Selection

    func focusSelectedAgent() {
        if let remote = selectedRemoteAgent {
            selectRemoteAgent(hostID: remote.hostID, agentID: remote.agentID)
        } else if let id = selectedAgentID {
            selectAgent(id)
        }
    }

    /// A Needs you or Recents row.
    func selectSidebarRow(_ row: SidebarRowID) {
        switch row {
        case .local(let id): selectAgent(id)
        case .remote(let ref): selectRemoteAgent(hostID: ref.hostID, agentID: ref.agentID)
        case .design(let id): openDesign(id)
        case .remoteDesign(let ref): openRemoteDesign(ref)
        case .dispatch: openFleet()
        }
    }

    /// The person picked a row. Picking the thread already open puts them back in its composer.
    func pickSidebarRow(_ row: SidebarRowID) {
        let again = selectedSidebarRow == row
        selectSidebarRow(row)
        guard again, selectedSidebarRow == row, !ComposerKeyboard.isHeld(NSApp.keyWindow?.firstResponder) else { return }
        switch row {
        // A thread left in its terminal comes back to the terminal.
        case .local(let id) where focusedPaneID == agent(id: id)?.paneID: threadStores.input(for: id).focus()
        case .remote(let ref): remoteThreadStores.input(for: ref).focus()
        default: break
        }
    }

    func selectAgent(_ id: AgentID) {
        remoteInspectingAgent = nil
        guard !closingThreads.contains(.local(id)), let agent = state.agents.first(where: { $0.id == id }) else { return }
        ShepherdDiagnostics.shared.record(.threadSelected)
        willOpenSidebarThread(design(drawnBy: agent).map { .design($0.id) } ?? .local(id))
        leaveSidebarList()
        selectedRemoteAgent = nil
        if destination != nil { destination = nil }
        rememberThread(.local(id))
        selectedAgentID = id
        selectedSpaceID = agent.spaceID
        markAutomationRunsRead(id)
        // Shown now: its layout stays mounted from here on.
        if !shownTabIDs.contains(agent.tabID) { shownTabIDs.insert(agent.tabID) }
        openActivitySectionHoldingSelection()
        sidebarRevealRequest += 1
        focusedPaneID = restoredFocus(forTab: agent.tabID, fallback: agent.paneID)
    }

    func rememberThread(_ row: SidebarRowID) {
        selectionHistory.removeAll { $0 == row }
        selectionHistory.append(row)
    }

    /// Hide only the row while the host works. Closing a background thread never moves the reader.
    func beginClosingThread(_ row: SidebarRowID) -> Bool {
        guard closingThreads.insert(row).inserted else { return false }
        let shown = selectedRemoteAgent.map(SidebarRowID.remote) ?? selectedAgentID.map(SidebarRowID.local)
        guard destination == nil, shown == row else { return true }
        openPreviousThread()
        return true
    }

    /// The last thread read that is still listed, else the New thread page.
    func openPreviousThread() {
        for candidate in selectionHistory.reversed() where !closingThreads.contains(candidate) {
            if case .local(let id) = candidate, agent(id: id) != nil { selectAgent(id); return }
            if case .remote(let ref) = candidate, remoteAgent(ref) != nil {
                selectRemoteAgent(hostID: ref.hostID, agentID: ref.agentID); return
            }
        }
        selectedAgentID = nil
        openNewThread()
    }

    /// The pane to focus when entering `tabID`.
    func restoredFocus(forTab tabID: TabID, fallback: PaneID?) -> PaneID? {
        guard let layout = layout(forTab: tabID) else { return nil }
        return focusMemory.focus(enteringTab: tabID, layout: layout, fallback: fallback)
    }

    /// A space from the palette or the Space menu: the New thread page, in that project.
    func selectSpace(_ id: SpaceID) {
        guard state.spaces.contains(where: { $0.id == id }) else { return }
        selectedSpaceID = id
        openNewThread(in: id)
    }

    /// A remote row shows that agent's thread, served by its host.
    func selectRemoteAgent(hostID: UUID, agentID: AgentID) {
        let row = SidebarRowID.remote(RemoteAgentRef(hostID: hostID, agentID: agentID))
        guard !closingThreads.contains(row) else { return }
        rememberThread(row)
        willOpenSidebarThread(row)
        leaveSidebarList()
        remoteInspectingAgent = nil
        if destination != nil { destination = nil }
        selectedRemoteAgent = RemoteAgentRef(hostID: hostID, agentID: agentID)
        markRemoteAutomationRunsRead(hostID: hostID, agentID: agentID)
        let listed = remoteAgent(RemoteAgentRef(hostID: hostID, agentID: agentID))
        listedRemoteSelection = listed == nil ? nil : selectedRemoteAgent
        listedRemoteSelectionDrewDesign = listed?.designID != nil
        if let connection = remoteHosts.allConnections.first(where: { $0.id == hostID }),
           let agent = connection.state.agents.first(where: { $0.id == agentID }),
           let tab = connection.state.tabs.first(where: { $0.id == agent.tabID }) {
            remoteFocusedPaneID = agent.paneID ?? tab.layout.firstLeaf.id
        } else {
            remoteFocusedPaneID = nil
        }
        openActivitySectionHoldingSelection()
        sidebarRevealRequest += 1
    }

    /// Sheet-facing wrapper for remote creation; selection follows the new
    /// agent so the sheet closes onto its thread, mirroring local creation.
    func createRemoteAgent(
        hostID: UUID,
        spaceID: SpaceID,
        cwd: String?,
        model: String?,
        thinking: ThinkingLevel?,
        initialPrompt: String?,
        worktreeBranch: String? = nil,
        worktreeBase: String? = nil,
        worktreeFetchFirst: Bool? = nil,
        initialImages: [NativeImage] = [],
        serviceTier: ServiceTier? = nil,
        thinkingPicked: Bool = false,
        agentID: AgentID? = nil,
        attemptTaps: Int = 1,
        shown: (@MainActor (RemoteAgentRef) -> Void)? = nil
    ) async throws {
        let connection = remoteHosts.allConnections.first { $0.id == hostID }
        // A host that takes this Mac's id for it adds the thread, and pushes it, before it makes its checkout and starts its pi: it
        // shows and is selected then, as a thread on this Mac does (`startHostedAgent`). An older host's shows at its answer.
        // The id is the draft's across taps, so retrying a lost reply never duplicates the thread.
        let chosen = connection?.supportsCreateAgentID == true ? (agentID ?? AgentID()) : nil
        func preview(_ agentID: AgentID) {
            // The prompt shows while the host's pi starts, as the row the host's first snapshot carries.
            if let opening = OpeningPrompt(initialPrompt, images: initialImages, agentID: agentID) {
                remoteThreadStores.store(for: RemoteAgentRef(hostID: hostID, agentID: agentID))
                    .preview(opening.preview(model: model, thinking: thinking?.rawValue))
            }
        }
        final class Shown { var done = false }
        let once = Shown()
        let show = { @MainActor [weak self] (agentID: AgentID) in
            guard let self, !once.done else { return }
            once.done = true
            selectRemoteAgent(hostID: hostID, agentID: agentID)
            shown?(RemoteAgentRef(hostID: hostID, agentID: agentID))
        }
        if let chosen { preview(chosen) }
        // ponytail: polls the connection's state for the push, as `startHostedAgent` does; a push waiter if this shows.
        let onPush = Task { @MainActor [weak self] in
            guard let chosen else { return }
            while !Task.isCancelled, let self {
                if remoteHosts.allConnections.first(where: { $0.id == hostID })?.state.agents.contains(where: { $0.id == chosen }) == true {
                    show(chosen)
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { onPush.cancel() }
        let sent = connection?.transportID
        let agentID: AgentID
        do {
            agentID = try await remoteHosts.createAgent(
                hostID: hostID,
                spaceID: spaceID,
                cwd: cwd,
                model: model,
                thinking: thinking,
                initialPrompt: initialPrompt,
                worktreeBranch: worktreeBranch,
                worktreeBase: worktreeBase,
                worktreeFetchFirst: worktreeFetchFirst,
                initialImages: initialImages,
                serviceTier: serviceTier,
                agentID: chosen,
                thinkingPicked: thinkingPicked
            )
        } catch let error as RemoteHostClientError where error.leavesOutcomeUnknown {
            // The host goes on with the start: reporting a failure here would have it sent, and run, twice.
            guard let chosen, await UnansweredCreation.landed(look: { [weak self] in
                guard let connection = self?.remoteHosts.allConnections.first(where: { $0.id == hostID }) else { return .hostGone }
                if let failure = connection.phase.failure, !failure.retries { return .hostGone }
                guard connection.phase == .connected, !error.endedConnection || connection.transportID != sent else {
                    return .away(counts: true)
                }
                return UnansweredCreation.Sight(chosen, in: connection.state)
            }) else { throw error }
            agentID = chosen
        } catch let error as RemoteHostClientError where attemptTaps > 1 {
            // An older host answers a retried id with `invalid` (taken): presence decides. A first
            // tap's `invalid` is malformed, and fails at once as before.
            guard let chosen, case .rejected("invalid", _) = error, await UnansweredCreation.landed(look: { [weak self] in
                guard let connection = self?.remoteHosts.allConnections.first(where: { $0.id == hostID }) else { return .hostGone }
                if let failure = connection.phase.failure, !failure.retries { return .hostGone }
                guard connection.phase == .connected, !error.endedConnection || connection.transportID != sent else {
                    return .away(counts: true)
                }
                return UnansweredCreation.Sight(chosen, in: connection.state)
            }) else { throw error }
            agentID = chosen
        }
        if chosen == nil { preview(agentID) }
        show(agentID)
    }

    /// ⌘1–9: the first nine visible eligible thread rows, or of the
    /// project tree's open projects.
    func selectAgentDigit(_ digit: Int) {
        let recents = sidebarShortcutRows
        guard recents.indices.contains(digit - 1) else { return }
        pickSidebarRow(recents[digit - 1].id)
    }

    /// ⌘↑/↓: walk visible activity rows or open projects' threads, wrapping at the ends.
    func selectAdjacentAgent(_ delta: Int) {
        let rows = sidebarWalkRows
        guard !rows.isEmpty else { return }
        let selected = selectedSidebarRow
        let current = rows.firstIndex { $0.id == selected } ?? (delta > 0 ? rows.count - 1 : 0)
        selectSidebarRow(rows[(current + delta + rows.count) % rows.count].id)
    }

    func layout(forTab id: TabID) -> PaneNode? {
        state.tabs.first { $0.id == id }?.layout
    }

    /// Focus follows the last terminal (or the thread) focused in the active layout, falling back
    /// to the selected agent's own thread and then the layout's first leaf.
    func syncFocus() {
        guard let tab = activeTab else {
            focusedPaneID = nil
            return
        }
        let agentPane = selectedAgent.flatMap { $0.tabID == tab.id ? $0.paneID : nil }
        focusedPaneID = restoredFocus(forTab: tab.id, fallback: agentPane)
    }
}
