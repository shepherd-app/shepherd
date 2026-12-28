import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// The background service's client, with the host's workspace as the app's own: the host on this
/// Mac pushes its state into `adopt`, so the sidebar, the thread,
/// its menus and dialogs are the app's local ones. What they change goes to the host through the
/// connection, under the same view-model methods (`localRef`). The connection is transport only:
/// no host list, picker or page shows it (`RemoteHostStore.connections`).
extension ShepherdViewModel {
    /// The background host on this Mac, whose workspace is the app's own; nil until it connects.
    var localHost: RemoteHostStore.Connection? { remoteHosts.localHost }

    /// The host's handle on one of the app's agents, when the background host owns it.
    func localRef(_ id: AgentID) -> RemoteAgentRef? {
        localHost.map { RemoteAgentRef(hostID: $0.id, agentID: id) }
    }

    /// Connects the background host on this Mac (`ShepherdApp`), its workspace taken as the app's own.
    @discardableResult
    func connectLocalHost(socket: String) -> RemoteHostStore.Connection {
        // The host keeps its designs beside its socket, in its support folder on this Mac.
        localHostDesigns = DesignStore(directory: URL(fileURLWithPath: socket).deletingLastPathComponent()
            .appendingPathComponent("designs", isDirectory: true))
        adoptLocalHost()
        return remoteHosts.addLocalHost(name: NewThreadPlaces.thisMac, socket: socket)
    }

    /// Takes the background host's workspace as the app's own (`connectLocalHost`, before the host
    /// is added). Its threads' revision hints go to the host.
    func adoptLocalHost() {
        // The host keeps its own settings from the shared preferences: each side follows the other's writes.
        settings.followOtherProcesses()
        // Its design systems are the Designs page's own.
        remoteHosts.onLocalDesignSystemsChanged = { [weak self] in self?.designSystemsChanged() }
        remoteHosts.onLocalDesignNotesChanged = { [weak self] in self?.designThreadNotesChanged($0) }
        remoteHosts.onLocalDesignImportProgress = { [weak self] in self?.designImporting?.apply($0) }
        remoteHosts.onLocalDesignGitChanged = { [weak self] id in
            if self?.designGitStates[id] != nil { self?.refreshDesignGit(id) }
        }
        remoteHosts.leavesQueuedLocalHostState = { [weak self] in self?.leavesQueuedHostState ?? false }
        remoteHosts.onLocalHostRepairRequired = { [weak self] message in
            self?.actionError = ActionError(title: "Workspace needs repair", message: message)
        }
        remoteHosts.onLocalHostState = { [weak self] state, newerQueued in
            guard let self else { return }
            let automations = self.state.automations.map(\.id)
            self.receiveLocalHostState(state, newerQueued: newerQueued)
            // The host's `automationsChanged` arrives before the state that moved it: an automation
            // that came or went reads the runs again against the state that has it.
            if self.state.automations.map(\.id) != automations { self.refreshAutomationTriggers() }
        }
        // An agent's notify: a click opens the thread here.
        remoteHosts.onLocalAgentNotify = { [weak self] agentID, title, body in
            guard let self, let agent = self.latestState.agents.first(where: { $0.id == agentID }) else { return }
            self.notifications.post(AgentBanners.agentNotify(agent, title: title, body: body))
        }
        // A finished tool and the thread's rotation notice.
        remoteHosts.onLocalToolFinished = { [weak self] agentID, _ in self?.recordSidebarActivity(agentID) }
        remoteHosts.onLocalThreadNotice = { [weak self] agentID, message in
            self?.threadStores.store(for: agentID).reportActionNotice(message)
        }
        // The host's automation triggers and banners.
        // A named loop's cycle reads just that loop again; anything else reads every automation's status and runs.
        remoteHosts.onLocalAutomationsChanged = { [weak self] automationID, cycleID in
            self?.localAutomationsChanged(automationID, cycleID: cycleID)
        }
        remoteHosts.onLocalAutomationNotify = { [weak self] title, body, kind, loop in
            self?.postAutomationBanner(title: title, body: body, loop: loop, kind: kind)
        }
        // Another host's loop changed: read that loop again, so its row and a waiting Pick show at once.
        remoteHosts.onRemoteLoopChanged = { [weak self] host, automationID in
            guard let self else { return }
            Task { await self.loadLoop(AutomationKey(host: host, automation: automationID)) }
        }
        // The sidebar's pull request badges: the host looks them up.
        remoteHosts.onLocalPullRequestLinks = { [weak self] links, notes in self?.applyPullRequestLinks(links, notes: notes) }
        // Settings pages that read the host's stores follow its changes, and catch up on each connect.
        remoteHosts.onLocalSettingsChanged = { [weak self] page in Task { await self?.localHostSettingsChanged(page) } }
        let connected = remoteHosts.onHostConnected
        remoteHosts.onHostConnected = { [weak self] hostID in
            connected?(hostID)
            guard let self, hostID == self.localHost?.id else { return }
            Task { for page in RemoteSettingsPage.allCases { await self.localHostSettingsChanged(page) } }
            self.refreshAutomationTriggers()
            // A host that started again knows no focus: tell it.
            self.syncFocusedThread()
        }
        // The host says when an agent's pi stopped and why, opened or not: the thread's
        // can't-start and sign-in cards.
        remoteHosts.onLocalAgentStartProblem = { [weak self] id, problem in
            self?.agentStopped(id, problem: problem, stopped: problem != nil)
        }
        let remoteChanged = remoteHosts.onNativeThreadChanged
        remoteHosts.onNativeThreadChanged = { [weak self] ref in
            guard let self, ref.hostID == self.localHost?.id else { remoteChanged?(ref); return }
            self.threadStores.existing(for: ref.agentID)?.revisionAvailable()
            self.reconcileSidebarOpeningTurn(ref.agentID)
        }
    }

    /// Keeps every Mac's accounts between launches. The background host here has a new id each launch.
    func keepAccounts(in cache: AccountListingCache) {
        harnessAccountConfig.keep(in: cache) { [weak self] id in id == self?.localHost?.id ? RemoteHostStore.thisMacListing : id }
    }

    /// Reads a connected Mac's accounts ahead of its harness pages. This Mac's Pi page has its own (`piAuth`).
    func readAccountsAhead(on hostID: UUID) {
        guard let connection = remoteHosts.allConnections.first(where: { $0.id == hostID }), let client = connection.settingsClient else { return }
        harnessAccountConfig.readAccountsAhead(on: SettingsHost(id: hostID, name: connection.config.name, client: client, capabilities: connection.capabilities),
                                               pi: !connection.isLocalHost)
    }

    /// A Settings page's data changed on the host: the page reads it again.
    func localHostSettingsChanged(_ page: RemoteSettingsPage) async {
        switch page {
        case .instructions: await instructions.localFilesChanged()
        case .suggestions: await suggestions.refresh()
        case .skills:
            guard case .skills(let snapshot)? = try? await localHost?.skillsClient?.skills(.fetch) else { return }
            skills.hostChanged(Self.thisMacSkills, snapshot)
        case .hooks: hooks.reload()
        case .mcp: mcp.reload()
        case .apps: apps.reload()
        case .harnessAccounts:
            // The host saw something change, which may be codex or agy: this app's pickers follow its own look.
            await settings.lookAtHarnesses()
            harnessAccountsRevision &+= 1
        // The list, unless a profile is open in the editor: its draft is the person's.
        case .subagents: if !subagentDefinitions.editing { await subagentDefinitions.refresh() }
        case .slashCommands:
            guard let host = try? remoteHosts.thisMacHost(), let settings = try? await host.hostSettings() else { return }
            slashCommands.catalog = settings.slashCommands
        case .remote: await refreshRemoteListener()
        case .dictation: await syncDictationVocabulary()
        case .fleetPressure: await fleet.refresh()
        case .fleet:
            await fleet.refresh()
            // A host that started again (or this app's connection to it) forgot the page is on screen.
            if fleet.wantsWatch { await fleet.watch(true) }
        }
    }

    /// The subagents the host's threads published, as this app's own threads' (`applyAgentChildren`).
    /// The host sweeps stale rows itself, so none are swept here (`syncChildSweepTimer`).
    func syncLocalHostChildren() {
        guard let host = localHost else { return }
        let published = host.children
        for (id, rows) in published where childRuns.children(of: id) != rows { applyAgentChildren(id, rows) }
        for id in childRuns.rows.keys where published[id] == nil { applyAgentChildren(id, []) }
    }

    /// The threads whose revisions are pushed: those on screen and those opening a turn.
    func watchThreadRevisions(of ids: Set<AgentID>) {
        remoteHosts.updateLocalThreadHints(live: ids)
    }

    /// One Issues & PRs request, answered by the background host with the workspace's threads and folders.
    func forge(_ request: RemoteForgeRequest) async -> Result<RemoteForgeResult, ForgeError> {
        await remoteHosts.localForge(request)
    }

    /// A space change, persisted on the background host. Ordered after earlier changes (`enqueuePersistence`).
    func persistSpace(_ id: SpaceID, _ description: String, failureTitle: String, host action: RemoteSpaceAction) {
        let hosts = remoteHosts
        enqueuePersistence(description, failureTitle: failureTitle) { [weak self] in
            guard let hostID = self?.localHost?.id else { throw BackgroundHostClient.HostStarting() }
            try await hosts.spaceAction(hostID: hostID, spaceID: id, action)
        }
    }

    /// The models the workspace's pi offers: the host's, or what it last said while it can't answer. With nothing saved it
    /// waits for This Mac's host to connect, so a picker says it is loading rather than that nothing is signed in. A connected
    /// host that fails the ask failed every harness's list: nothing says they are signed out.
    func modelListing() async -> ModelListing {
        await verifiedModelListing().listing
    }

    /// Reads this Mac's host catalog and reports whether the answer was verified live for the current catalog revision.
    func verifiedModelListing() async -> (listing: ModelListing, revision: UUID?) {
        while remoteHosts.knownModels(hostID: nil) == nil, localHost?.phase != .connected, !Task.isCancelled {
            await localModelsMoved()
        }
        let unanswered = ModelListing(models: [], defaultModel: nil, failedHarnesses: harnessesOn.map(\.id.rawValue))
        if let host = localHost {
            let revision = host.modelCatalogID
            if let listing = try? await remoteHosts.listModels(hostID: host.id) {
                let verified = revision != nil && host.modelCatalogID == revision && host.phase == .connected ? revision : nil
                return (listing, verified)
            }
        }
        return (remoteHosts.knownModels(hostID: nil) ?? unanswered, nil)
    }

    /// Returns once This Mac's host or its saved models change, or the task is cancelled.
    private func localModelsMoved() async {
        let (changes, moved) = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = (localHost?.phase, remoteHosts.knownModels(hostID: nil))
        } onChange: {
            moved.finish()
        }
        for await _ in changes {}
    }

    /// A picker's Try again: has a host (nil: This Mac's) ask the harnesses it couldn't read again. Its listing, read next,
    /// has what they answered.
    func retryFailedModels(hostID: UUID?) async {
        guard let id = hostID ?? localHost?.id else { return }
        _ = try? await remoteHosts.listModels(hostID: id, retryFailed: true)
    }

    /// A Mac was forgotten: nothing stays pointed at it. Its accounts page shows This Mac's, and a New thread draft moves to a
    /// place that is still there.
    func hostWasRemoved(_ hostID: UUID) {
        harnessAccountConfig.remove(host: hostID)
        if harnessSettingsHostID == hostID { harnessSettingsHostID = nil }
        if newThread.place?.host == hostID, destination == .newThread { newThread.prepare(for: self) }
    }

    /// A thread's requests: to the host that runs it.
    func nativeThread(_ id: AgentID, request: NativeThreadRequest) async throws -> NativeThreadResult {
        // Nothing left this device: a send keeps its words and images (`NativeThreadStore.notSentCode`).
        guard let ref = localRef(id) else {
            throw RemoteHostClientError.rejected(code: "not_sent", message: BackgroundHostClient.HostStarting().description)
        }
        return try await remoteHosts.nativeThread(ref, request: request)
    }
}
