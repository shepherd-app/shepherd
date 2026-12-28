import Foundation
import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

extension ShepherdViewModel {
    /// The workspace follows the sidebar: selected agent → its layout;
    /// otherwise the space's main (first) layout.
    var activeTab: Tab? { workspaceSelection.activeTab }

    /// Which layouts the workspace mounts, and which one shows.
    private var workspaceSelection: WorkspaceSelection {
        WorkspaceSelection(
            state: workspaceStructure,
            selectedSpaceID: selectedSpaceID,
            selectedAgentID: selectedAgentID,
            remoteSelectionActive: selectedRemoteAgent != nil,
            // A Project page left over from before the experiment went off covers nothing.
            destination: projectsEnabled || !isProjectDestination ? destination : nil,
            parkedTabIDs: parkedTabIDs,
            shownTabIDs: shownTabIDs,
            agentIndex: agentIndex
        )
    }

    /// The sidebar's edge is being dragged: the column changes width on every step, and a hidden layout holding a terminal
    /// follows the column's size (a layout pass and a new grid for its shell each), so each keeps the size the column had when
    /// the drag began and takes the final one when it ends, as in a window's live resize (`AgentLayoutDeck.Container`).
    /// Called on every step; only the first one counts.
    func beginSidebarDrag() {
        if sidebarDragFrozenSize == nil { sidebarDragFrozenSize = workspaceColumn.size }
    }

    func endSidebarDrag() {
        if sidebarDragFrozenSize != nil { sidebarDragFrozenSize = nil }
    }

    /// Every layout the workspace keeps mounted (see `WorkspaceSelection`), built once per change:
    /// the workspace body and the parking sweep each ask on every render.
    var mountedTabs: [Tab] {
        let selection = workspaceSelection
        if let cached = mountedTabsCache, cached.selection == selection { return cached.tabs }
        let tabs = selection.mountedTabs
        mountedTabsCache = (selection, tabs)
        return tabs
    }

    /// Cold parking bookkeeping, called by the workspace view on every active-tab change, which
    /// covers all selection paths: the newly visible layout is unparked,
    /// recorded as shown and forgotten as hidden; every other mounted layout
    /// that has no hidden timestamp yet gets one now.
    func noteActiveTabVisited() {
        let active = activeTabID
        if let active {
            parkedTabIDs.remove(active)
            if !shownTabIDs.contains(active) { shownTabIDs.insert(active) }
            tabHiddenSince.removeValue(forKey: active)
        }
        let liveTabIDs = Set(state.tabs.map(\.id))
        for tab in mountedTabs where tab.id != active && tabHiddenSince[tab.id] == nil {
            tabHiddenSince[tab.id] = Date()
        }
        tabHiddenSince = tabHiddenSince.filter { liveTabIDs.contains($0.key) }
        parkedTabIDs = parkedTabIDs.filter { liveTabIDs.contains($0) }
        if !shownTabIDs.isSubset(of: liveTabIDs) { shownTabIDs.formIntersection(liveTabIDs) }
        syncParkSweepTimer()
    }

    /// Park layouts that have been hidden past the delay. Runs only while
    /// a layout that can park (one holding a terminal pane) is hidden and
    /// unparked, so a workspace of thread-only agents pays nothing.
    private func syncParkSweepTimer() {
        let terminalTabs = WorkspaceSelection.terminalTabs(in: state)
        let pending = tabHiddenSince.keys.contains { !parkedTabIDs.contains($0) && terminalTabs.contains($0) }
        guard pending else {
            parkSweepTimer?.invalidate()
            parkSweepTimer = nil
            return
        }
        guard parkSweepTimer == nil else { return }
        parkSweepTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweepColdPanes() }
        }
    }

    func sweepColdPanes(now: Date = Date()) {
        let candidates = WorkspaceSelection.coldParkCandidates(
            hiddenSince: tabHiddenSince, activeTabID: activeTabID, terminalTabs: WorkspaceSelection.terminalTabs(in: state), now: now
        ).subtracting(parkedTabIDs)
        guard !candidates.isEmpty else {
            syncParkSweepTimer()
            return
        }
        parkedTabIDs.formUnion(candidates)
        syncParkSweepTimer()
    }

    /// The agents whose thread a mounted layout draws, the visible one and the hidden: the threads holding row views
    /// (`NativeThreadStores.mounted`). A layout cold parking or a Project took out, or nobody has shown, holds none. A tab's
    /// thread is the one the deck draws (`AgentLayoutModel.Resolver`): its first agent's, when that agent owns a pane of it.
    func mountedThreadAgents() -> Set<AgentID> {
        var agentsByTab: [TabID: Agent] = [:]
        for agent in state.agents where agentsByTab[agent.tabID] == nil { agentsByTab[agent.tabID] = agent }
        var mounted = Set<AgentID>()
        for tab in mountedTabs {
            guard let agent = agentsByTab[tab.id],
                  tab.layout.leaves.contains(where: { primaryAgent(in: tab, pane: $0, agents: [agent]) != nil }) else { continue }
            mounted.insert(agent.id)
        }
        return mounted
    }

    /// The remote threads that are pages of the remote deck (`RemoteDeckPages`): the ones holding row views, hidden or not.
    func mountedRemoteThreads() -> Set<RemoteAgentRef> {
        var states: [UUID: ShepherdState] = [:]
        for ref in remoteDeckRefs where states[ref.hostID] == nil {
            states[ref.hostID] = remoteHosts.allConnections.first { $0.id == ref.hostID }?.state
        }
        return Set(RemoteDeckPages.pages(shown: remoteDeckRefs, selected: nil, inspecting: nil, states: states).pages)
    }

    /// What the stores' passes (`NativeThreadStores.busy`) wait out: the person typing or scrolling, or a thread on screen, local or
    /// remote, changed since `stream` last looked (a reply streaming in). Typing and scrolling are named first, so that they never
    /// use up the patience a stream is owed. `stream` looks every time, whichever is returned.
    func passWait(_ stream: UserActivity.Stream) -> ThreadPassWait {
        let streaming = stream.changed(threadStores.shownVersions().merging(remoteThreadStores.shownVersions()) { $1 })
        return userActivity.inputRecent ? .input : streaming ? .streaming : .idle
    }

    /// The visible layout's id, without copying a `Tab`.
    var activeTabID: TabID? { workspaceSelection.activeTabID }

    // MARK: Persistence plumbing

    /// Append one workspace write to the serialized host-mutation tail.
    /// Local state may lead briefly for responsive UI, but a failed write
    /// always restores both mirrors from the host's committed snapshot.
    /// `failureTitle` names a person's own edit ("Couldn’t rename the agent"): its failure shows
    /// in the error sheet instead of snapping back in silence. Exit cleanups pass none.
    func enqueuePersistence(
        _ description: String,
        failureTitle: String? = nil,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        let previous = persistenceTail
        persistenceTail = Task { @MainActor [weak self] in
            if let previous {
                await previous.value
            }
            guard let self else { return }
            do {
                try await operation()
            } catch {
                // Silent by design: a failed background write self-heals via
                // reconcile, and audible feedback here beeps from test runs
                // and post-hoc races (e.g. removing an already-removed tab).
                NSLog("Shepherd: \(description) failed: \(error)")
                if let failureTitle { self.fail(failureTitle, error) }
                self.reconcileFromServer()
            }
        }
    }

    /// Reconcile optimistic UI state after a queued persistence failure.
    private func reconcileFromServer() {
        guard let canonical = localHost?.state else { return }
        adopt(canonical)
    }

    // MARK: Terminals

    /// Whether ⌘W has a terminal (or review, or remote inspector) to close: File ▸ Close Terminal
    /// is disabled otherwise, instead of beeping.
    var canCloseTerminal: Bool {
        if let remote = selectedRemoteAgent {
            if remoteInspectingAgent == remote, remoteVisibleTab(remote) != nil { return true }
            if let review = remoteReviews[remote], remoteFocusedPaneID == review.paneID { return true }
            guard let connection = remoteHosts.allConnections.first(where: { $0.id == remote.hostID }),
                  let agent = connection.state.agents.first(where: { $0.id == remote.agentID }),
                  let tab = connection.state.tabs.first(where: { $0.id == agent.tabID }) else { return false }
            let focus = remoteFocusedPaneID.flatMap { tab.layout.contains($0) ? $0 : nil } ?? agent.paneID ?? tab.layout.firstLeaf.id
            return tab.layout.leaf(withID: focus)?.agentID == nil
        }
        guard let tab = activeTab else { return false }
        let focus = focusedPaneID.flatMap { tab.layout.contains($0) ? $0 : nil } ?? tab.layout.firstLeaf.id
        return tab.layout.leaf(withID: focus)?.agentID == nil
    }

    /// The shared editor can only own Back and Save on the page that opened its file.
    var editingInstructions: Bool {
        guard instructions.editing else { return false }
        switch instructions.file {
        case .agents: return settingsSection == .instructions
        case .appendSystem: return settingsSection == .pi && harnessSettingsHostID == nil
        }
    }

    /// File ▸ Save: the Settings page that has a file to save, or nil for no item at all.
    var saveMenuItem: (title: String, enabled: Bool)? {
        guard showSettings else { return nil }
        switch settingsSection {
        case .subagents: return ("Save Subagent File", subagentDefinitions.canSave)
        case _ where editingInstructions: return ("Save \(instructions.file.fileName)", instructions.canSave)
        case .projects:
            return ("Save Space File", !projects.showingBrowser && !projects.showingHooks && projects.fileLoaded && !projects.saving && projects.selected?.unavailable == nil)
        default: return nil
        }
    }

    func saveSettingsFile() async {
        guard showSettings else { return }
        if settingsSection == .subagents { await subagentDefinitions.save() }
        else if editingInstructions { await instructions.save() }
        else if settingsSection == .projects { await projects.save() }
    }

    /// ⌘W: closes the terminal that has the keyboard. The thread is never closed (⌘⇧W deletes
    /// the agent): closing it would strand a running pi with nothing to come back to. The tab
    /// goes at once and the keyboard returns to the thread; a terminal still Starting is closed
    /// too (`TerminalTabOverlay`).
    func closeFocusedTerminal() {
        if let remote = selectedRemoteAgent {
            if remoteInspectingAgent == remote, let tab = remoteVisibleTab(remote) {
                controlRemoteInspector(remote, action: .close(paneID: remoteFocusedPaneID ?? tab.layout.firstLeaf.id))
                return
            }
            if let review = remoteReviews[remote], remoteFocusedPaneID == review.paneID { cancelReview(review); return }
            guard let connection = remoteHosts.allConnections.first(where: { $0.id == remote.hostID }),
                  let agent = connection.state.agents.first(where: { $0.id == remote.agentID }),
                  let tab = connection.state.tabs.first(where: { $0.id == agent.tabID }) else {
                NSSound.beep()
                return
            }
            let key = TerminalPanelKey(host: remote.hostID, tab: tab.id)
            if terminalPanels.isStarting(remoteFocusedPaneID, in: key), let starting = remoteFocusedPaneID {
                abandonStartingTerminal(starting, key: key)
                return
            }
            let focus = remoteFocusedPaneID.flatMap { tab.layout.contains($0) ? $0 : nil }
                ?? agent.paneID ?? tab.layout.firstLeaf.id
            guard tab.layout.leaf(withID: focus)?.agentID == nil else {
                NSSound.beep()
                return
            }
            closeTerminalPane(focus, key: key, ref: remote, thread: agent.paneID, layout: tab.layout)
            return
        }
        guard let tab = activeTab else { NSSound.beep(); return }
        let key = TerminalPanelKey(host: nil, tab: tab.id)
        if terminalPanels.isStarting(focusedPaneID, in: key), let starting = focusedPaneID {
            abandonStartingTerminal(starting, key: key)
            return
        }
        let focus = focusedPaneID.flatMap { tab.layout.contains($0) ? $0 : nil } ?? tab.layout.firstLeaf.id
        if tab.layout.leaf(withID: focus)?.agentID != nil {
            NSSound.beep()
            return
        }
        if !closeLocalPane(focus) { NSSound.beep() }
    }

    /// Close a local leaf using the same layout mutation as ⌘W. Review leaves have no terminal
    /// session, but using this path keeps their persisted layout and focus behavior identical to
    /// an ordinary terminal's.
    @discardableResult
    func closeLocalPane(_ paneID: PaneID) -> Bool {
        guard let tabIndex = state.tabs.firstIndex(where: { $0.layout.contains(paneID) }),
              let pane = state.tabs[tabIndex].layout.leaf(withID: paneID),
              pane.agentID == nil,
              state.tabs[tabIndex].layout.closing(pane: paneID) != nil else {
            return false
        }
        let layout = state.tabs[tabIndex].layout
        let tabID = state.tabs[tabIndex].id
        guard let agent = state.agents.first(where: { $0.tabID == tabID }), let ref = localRef(agent.id) else { return false }
        discardReviewSession(paneID)
        // The tab goes and the keyboard returns to the thread now; the background host closes
        // its terminal and the layout follows its push.
        closeTerminalPane(paneID, key: TerminalPanelKey(host: nil, tab: tabID), ref: ref, thread: agent.paneID, layout: layout)
        return true
    }

    // MARK: Session lifecycle

    /// Retry in an agent's Can't start banner: starts its pi again (`newConversation`: without
    /// looking for the conversation it was resuming).
    func retryAgentStart(_ agentID: AgentID, newConversation: Bool = false, model: String? = nil) {
        // A thread whose folder is still gone: choose where it went (Locate Folder…) instead. Not while its banner asks
        // for its harness, whose Retry asks about only that.
        if threadStores.store(for: agentID).startProblem?.kind != .harnessMissing,
           let agent = state.agents.first(where: { $0.id == agentID }),
           let cwd = state.tabs.first(where: { $0.id == agent.tabID })?.layout.leaf(withID: agent.paneID ?? PaneID())?.cwd,
           !SessionServer.folderExists(cwd) {
            // The space's picker only when the space's folder went and took this one with it: a
            // worktree lives elsewhere, and moving the space would leave this thread where it is.
            if let space = state.spaces.first(where: { $0.id == agent.spaceID }), !space.holdsThreads, !SessionServer.folderExists(space.path),
               SessionServer.relocated(cwd, from: space.path, to: space.path) != nil {
                locateSpaceFromPanel(agent.spaceID)
            } else {
                spacePickerTarget = .relocateThread(agentID)
            }
            return
        }
        // The Retry carries what its card reviewed: capture before restarting clears it. An
        // explicit model pick wins over the mirrored record.
        let store = threadStores.store(for: agentID)
        let retry = store.startProblem?.heldOpening
        let reviewed = model ?? state.agents.first(where: { $0.id == agentID })?.model
        store.restarting()
        guard let ref = localRef(agentID) else { return }
        // Its row stops reading "can't start" at once, as the banner goes; a failed start says so again.
        agentStopped(agentID, problem: nil, stopped: false)
        // The background host runs the agent's pi and starts it again.
        Task {
            do { try await remoteHosts.agentAction(ref, action: .restartPi(newConversation: newConversation, model: reviewed, retry: retry)) }
            catch { fail("Couldn’t start the agent", error) }
        }
    }

    /// An agent's pi stopped because an extension failed to load. When it is one of the user's
    /// own that they switched on (Settings ▸ Pi ▸ Your extensions), it is switched off for
    /// launches with pi's reason, and the agent starts again without it; any other extension's
    /// failure (Shepherd's own, a project's) leaves the agent waiting with Retry, as before.
    func switchOffFailedExtensions(_ agentID: AgentID, problem: NativeStartProblem) {
        let failures = YourPiImport.extensionFailures(in: problem.lines)
        guard !failures.isEmpty else { return }
        let imports = pi.importedState()
        Task { [weak self] in
            let names = await Task.detached(priority: .userInitiated) { () -> [String] in
                failures.compactMap { failure in (try? imports.extensionFailed(path: failure.path, reason: failure.reason, lines: problem.lines)) ?? nil }
            }.value
            guard let self, !names.isEmpty else { return }
            ShepherdLog.info("switched off your extension(s) \(names.joined(separator: ", ")) after they failed to load; starting the agent without them")
            await yourPi.refresh()
            retryAgentStart(agentID)
        }
    }

    // MARK: Agents

    func renameSelectedAgent() {
        if let remote = selectedRemoteAgent {
            remoteRenameTarget = remote
            return
        }
        guard let id = selectedAgentID else { return }
        agentRenameTarget = id
    }

    func deleteSelectedAgent() {
        if let remote = selectedRemoteAgent {
            requestRemoteDelete(remote)
            return
        }
        guard let agent = selectedAgent else { return }
        requestDeleteAgent(agent.id)
    }

    /// User-initiated local deletes confirm unless this action was remembered. Worktree
    /// deletion has its own choice and still warns about unreconciled work.
    func requestDeleteAgent(_ id: AgentID) {
        guard let agent = state.agents.first(where: { $0.id == id }) else { return }
        if agent.worktreeBranch != nil { requestWorktreeDelete(id) }
        else if settings.skipped(.deleteAgent) != nil { deleteAgent(id) }
        else { agentDeleteTarget = id }
    }

    /// A worktree agent's checkout: its own path, or where its branch's worktree would be.
    /// Empty when its space is gone.
    func worktreeCheckoutPath(_ agent: Agent) -> String {
        agent.worktreePath ?? state.spaces.first { $0.id == agent.spaceID }
            .map { GitWorktree.destination(repo: $0.path, branch: agent.worktreeBranch ?? "") } ?? ""
    }

    /// Delete Worktree Agent: the dialog, unless Settings ▸ Worktrees remembers a delete. A
    /// remembered removal probes the checkout first and still shows the dialog (with its
    /// warning) when work would be lost or there is no checkout to probe.
    func requestWorktreeDelete(_ id: AgentID) {
        guard agent(id: id) != nil else { return }
        switch settings.worktreeDeleteAction {
        case .ask: worktreeDeleteTarget = id
        case .keepWorktree: deleteAgent(id)
        case .removeWorktree:
            guard let ref = localRef(id) else { worktreeDeleteTarget = id; return }
            removeHostWorktree(ref, confirmed: nil)
        }
    }

    /// Optimistic; see `renameThread`.
    func renameAgent(_ id: AgentID, to name: String) { renameThread(.local(id), to: name) }

    /// Persist retirement and wait for the actual process exits before removing a checkout.
    func deleteWorktreeAgent(_ id: AgentID, removeWorktree: Bool) {
        guard removeWorktree else { deleteAgent(id); return }
        guard let ref = localRef(id) else { return fail("Couldn’t delete the worktree", BackgroundHostClient.HostStarting()) }
        // The checkout the dialog showed, with the loss it warned of.
        removeHostWorktree(ref, confirmed: hostWorktreeInfo[id], askBeforeLoss: false)
    }

    func deleteAgent(_ id: AgentID) {
        guard beginClosingThread(.local(id)) else { return }
        enqueuePersistence("agent deletion", failureTitle: "Couldn’t delete the agent") {
            do { try await self.deleteAgentPersisted(id) }
            catch {
                self.closingThreads.remove(.local(id))
                throw error
            }
        }
    }

    func deleteAgentPersisted(_ id: AgentID) async throws {
        guard let ref = localRef(id) else { throw BackgroundHostClient.HostStarting() }
        try await remoteHosts.agentAction(ref, action: .deleteKeepingWorktree)
        cancelReviews(for: id)
        subagentInspector.runByAgent.removeValue(forKey: id)
        childRuns.clear(agent: id)
        forgetNotifications(of: id)
        forgetPullRequestLink(id)
        selectionHistory.removeAll { $0 == .local(id) }
        if let canonical = localHost?.state { adopt(canonical) }
    }

}

// MARK: Sign-in

extension ShepherdViewModel {
    /// Settings ▸ Pi ▸ Sign-in's nav dot: a sign-in expired, or a provider an agent waits on
    /// isn't signed in.
    var piSignInNeedsAttention: Bool {
        PiSignInPage.make(survey: yourPi.survey ?? YourPiSurvey(), expired: piAuth.expired, needed: piAuth.needed,
                          providers: piAuth.providers).needsAttention
    }

    /// Opens Settings ▸ Pi ▸ Sign-in, scrolled to `provider` when there is one, and starts its
    /// sign-in (`/login anthropic`, an agent's Sign in to Anthropic). A provider Shepherd doesn't
    /// know opens the page as it is.
    func openSignIn(_ provider: String? = nil, start: Bool = true, origin: PiSignInSession.Origin = .settings, agentID: AgentID? = nil) {
        let agent = agentID.flatMap { id in latestState.agents.first { $0.id == id } } ?? selectedAgent
        if (origin == .slash || origin == .agentCard), let engine = agent?.engine,
           [.kestrel, .muse, .claude, .codex, .antigravity].contains(engine) {
            openHarnessSettings(engine)
            return
        }
        settingsSection = .pi
        showSettings = true
        guard let provider else { return }
        piAuth.focus = provider
        guard start else { return }
        let known = piAuth.providers?.contains { $0.id == provider } ?? ThreadAuthNotice.known(provider)
        if known {
            piAuth.signIn(provider, origin: origin)
        } else {
            Task { [weak self] in
                guard let self else { return }
                await piAuth.refreshProviders()
                if piAuth.providers?.contains(where: { $0.id == provider }) == true {
                    piAuth.signIn(provider, origin: origin)
                }
            }
        }
    }
}

// MARK: Agents not signed in

extension ShepherdViewModel {
    /// The provider a local agent's model uses (its own, else the default every launch resolves to); nil when none names one.
    func provider(of agentID: AgentID) -> String? {
        (latestState.agents.first { $0.id == agentID }?.model ?? settings.defaultModel(piHome: pi.home)).flatMap(FleetPlacement.provider(ofModel:))
    }
}

/// An agent whose pi can't start because nothing signs in for its model (AgentNotSignedIn).
struct NotSignedIn: Equatable {
    /// The provider it needs; nil when pi names none and its model says nothing.
    var provider: String?
    /// When its pi stopped.
    var at: Date
    /// Its first message waits, unread: a sign-in doesn't send it, the person's Retry does.
    var holdsMessage = false
}

extension ShepherdViewModel {
    /// An agent's pi stopped (or started again): it waits on a sign-in when pi said it can't reach
    /// a model, and Sign-in hears which providers agents wait on.
    func noteSignIn(_ agentID: AgentID, problem: NativeStartProblem?) {
        if let problem, problem.kind == .notSignedIn {
            let agent = latestState.agents.first { $0.id == agentID }
            let fallback = settings.agentDefaults.model ?? yourPi.survey?.shepherdDefaultModel
            let provider = PiAuthText.missingProvider(lines: problem.lines, model: agent?.model, defaultModel: fallback)
            notSignedIn[agentID] = NotSignedIn(provider: provider, at: Date(), holdsMessage: problem.holdsMessage == true)
        } else if notSignedIn[agentID] != nil {
            notSignedIn[agentID] = nil
        }
        // Keep the waiting IDs; the sign-in page joins them with the effective provider catalog.
        let other = Set(latestState.agents.filter { !$0.runsOnPi }.map(\.id))
        let needed = Set(notSignedIn.filter { !other.contains($0.key) }.values.compactMap(\.provider))
        if piAuth.needed != needed { piAuth.needed = needed }
    }

    /// A sign-in landed for `provider`: every agent waiting on it (or on no provider pi named)
    /// starts again, but one whose first message nothing has read, which its card's Retry sends. Returns how many.
    func retrySignedOutAgents(_ provider: String?) -> Int {
        let other = Set(latestState.agents.filter { !$0.runsOnPi }.map(\.id))
        let ids = notSignedIn.filter { !other.contains($0.key) && !$0.value.holdsMessage && (provider == nil || $0.value.provider == nil || $0.value.provider == provider) }.map(\.key)
        for id in ids { retryAgentStart(id) }
        return ids.count
    }

    /// "Use another model": an agent not signed in starts again on `model`.
    func useAnotherModel(_ agentID: AgentID, model: String) {
        let choice = AgentEngine.parse(model)
        guard choice.engine != .pi else {
            retryAgentStart(agentID, model: choice.model)
            return
        }
        switchStoppedAgent(agentID, to: model)
    }

    /// A stopped process cannot use another harness's ID as a launch override: the thread moves to that harness, which starts it.
    private func switchStoppedAgent(_ agentID: AgentID, to model: String) {
        Task {
            do {
                let result = try await nativeThread(agentID, request: .setModel(
                    expectedSessionID: "", generation: "", operationID: UUID(), model: model))
                if case .failure(let code, let message) = result {
                    throw RemoteHostClientError.rejected(code: code, message: message)
                }
                if case .accepted = result { notSignedIn[agentID] = nil }
            } catch { fail("Couldn’t switch models", error) }
        }
    }
}

// MARK: A start that failed

extension ShepherdViewModel {
    /// This Mac's thread's.
    func startActions(_ agentID: AgentID) -> ThreadStartActions {
        ThreadStartActions(host: "this Mac", installs: true, perform: { [weak self] action in
            guard let self else { return }
            switch action {
            case .retry, .locateFolder: retryAgentStart(agentID)
            case .startNewConversation: retryAgentStart(agentID, newConversation: true)
            case .signIn(.pi, _): openSignIn(provider(of: agentID), origin: .agentCard, agentID: agentID)
            case .signIn(let engine, _), .turnOn(let engine), .install(let engine): openHarnessSettings(engine)
            case .chooseModel: break
            }
        }, useModel: { [weak self] picked in
            guard let self else { return }
            let choice = AgentEngine.parse(picked)
            if choice.engine == latestState.agents.first(where: { $0.id == agentID })?.engine ?? .pi { retryAgentStart(agentID, model: choice.model) }
            else { switchStoppedAgent(agentID, to: choice.engine.rawValue + ":" + choice.model) }
        })
    }

    /// Another Mac's; nil where that Mac can't be asked to start it, whose thread keeps the composer's banner.
    func startActions(_ ref: RemoteAgentRef, engine: AgentEngine) -> ThreadStartActions? {
        guard let connection = remoteHosts.allConnections.first(where: { $0.id == ref.hostID }),
              NativeStartRestart.isOffered(by: connection.capabilities) else { return nil }
        let store = remoteThreadStores.store(for: ref)
        return ThreadStartActions(host: connection.config.name, installs: false, perform: { [weak self] action in
            switch action {
            case .retry, .startNewConversation:
                Task {
                    await NativeStartRestart.perform(action, store: store, offered: true, connected: true) {
                        try await self?.remoteHosts.agentAction(ref, action: $0)
                    }
                    self?.showStartRefusal(store)
                }
            case .signIn(let engine, _), .turnOn(let engine), .install(let engine): self?.openHarnessSettings(engine, hostID: ref.hostID)
            case .locateFolder, .chooseModel: break
            }
        }, useModel: { [weak self] picked in
            Task {
                guard let self else { return }
                await NativeStartRestart.use(picked, on: engine, store: store, offered: true, connected: true,
                                             send: { try await self.remoteHosts.agentAction(ref, action: $0) },
                                             ask: { try await self.remoteHosts.nativeThread(ref, request: $0) })
                self.showStartRefusal(store)
            }
        })
    }

    private func showStartRefusal(_ store: NativeThreadStore) {
        guard case .failed(let why)? = store.startRestart else { return }
        fail("Couldn’t start the agent", RemoteHostClientError.rejected(code: "refused", message: why))
    }
}

// MARK: /login

extension ShepherdViewModel {
    /// What a local agent's composer does with `/login` and `/logout`.
    var slashLoginActions: SlashLoginActions {
        SlashLoginActions(open: { [weak self] command in self?.openSlashLogin(command) },
                          choices: { [weak self] in self?.slashLoginChoices() ?? [] })
    }

    /// `/login` opens Sign-in, and with a provider scrolls there and starts it; `/logout` only
    /// scrolls there: signing out stays a click.
    func openSlashLogin(_ command: SlashLogin.Command) {
        switch command.verb {
        case .login: openSignIn(command.provider, origin: .slash)
        case .logout: openSignIn(command.provider, start: false, origin: .slash)
        }
    }

    /// The providers /login lists, with their states in Shepherd's pi now.
    func slashLoginChoices() -> [SlashLogin.Choice] {
        if piAuth.providers == nil { Task { [weak piAuth] in await piAuth?.refreshProviders() } }
        return SlashLogin.choices(PiSignInPage.make(survey: yourPi.survey ?? YourPiSurvey(), expired: piAuth.expired,
                                                  providers: piAuth.providers))
    }
}
