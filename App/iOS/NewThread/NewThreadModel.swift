import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One New thread form while it is on screen: the prompt, where it runs (host, repo, worktree),
/// model and thinking, images, and Start. The rules are `NewThreadRules` (ShepherdRemote),
/// which mirror the Mac's New thread page; this store asks the host and keeps the answers.
/// Rows are derived once per host change, never in a view's body.
@MainActor
@Observable
final class NewThreadModel {
    /// The form on screen, for the screenshot fixtures' `prepare`.
    @ObservationIgnored static weak var active: NewThreadModel?
    /// A form whose thread opened and then failed to start: the next New thread screen shows it again, draft and reason.
    @ObservationIgnored static var reclaimed: NewThreadModel?

    /// What a chip or row opened: on iPhone, Where it runs holds repo, host and worktree
    /// together; on iPad each is its own popover. `repo` and `branches` are also the pages
    /// Where it runs (and the iPad's worktree popover) push.
    enum Panel: Hashable {
        case workspace, repo, host, worktree, model, branches
    }

    var panel: Panel? {
        didSet { if panel != oldValue { workspacePath = [] } }
    }
    /// The pages pushed in Where it runs or the worktree popover: the repo list, the base branches.
    var workspacePath: [Panel] = []
    /// The part of Where it runs to show first: `.worktree` when the worktree line opened it.
    var workspaceAnchor: Panel?
    /// Saved as it is typed, so it outlives the app; a form opened later starts with it until a thread takes it.
    var prompt = "" { didSet { keptPrompt.save(prompt, replacing: oldValue) } }
    private(set) var hostID: UUID?
    private(set) var spaceID: SpaceID?
    private(set) var defaults = NewThreadDefaults()
    /// The model is one picked for the last thread, not a saved default (`NewThreadReadiness.Choice.picked`).
    private var startsOnPicked = false
    private(set) var modelOptions: [String] = []
    /// The host's catalog, once it answers: whether the chosen model takes a thinking level.
    private(set) var models: ModelListing? {
        didSet { if models != oldValue { harnessPicker = models.map { HarnessModelPicker(listing: $0) } } }
    }
    /// The picker's harnesses and models, derived once per catalog (`HarnessModelPicker`).
    private(set) var harnessPicker: HarnessModelPicker?
    /// The model the host starts a thread with when none is chosen (its `creationOptions`).
    private(set) var hostDefaultModel: String?
    /// The chosen repo's Startup model, as the same answer says it.
    @ObservationIgnored private var spaceModel: String?
    /// Cached rows are for display; Send needs the current connection's answer.
    private var verifiedCatalog: UUID?
    @ObservationIgnored private var catalogRequest = UUID()
    private(set) var repoQuery = ""
    /// The repo list's rows matching `repoQuery`.
    private(set) var repoMatches: [NewThreadRepoRow] = []
    /// The chosen repo's branches for the worktree's base (`creationBranchesCapability`).
    private(set) var branches: ChangesBranches?
    private(set) var branchesError: String?
    private(set) var branchQuery = ""
    private(set) var branchOptions: [ChangesBaseOption] = []
    private(set) var worktreeWanted = true
    private(set) var branch = ""
    private(set) var base = NewThreadBase()
    private(set) var attachments: [NewThreadAttachment] = []
    var pendingImports = 0
    var errorText: String?
    private(set) var starting = false
    private(set) var hostRows: [NewThreadHostRow] = []
    private(set) var repoRows: [NewThreadRepoRow] = []
    private(set) var inputs: [NewThreadHostInput] = []
    /// The folder browser pushed from Add repo.
    var folders: NewThreadFolderBrowser?

    @ObservationIgnored private let hosts: MobileHosts
    @ObservationIgnored private let threads: ThreadStores
    @ObservationIgnored private let navigator: MobileNavigator
    @ObservationIgnored private let preferredHost: UUID?
    @ObservationIgnored private let context: AgentRef?
    /// The thread will be an Orchestrator: it works in the space itself and hands its work to threads with worktrees of their own.
    let orchestrator: Bool
    @ObservationIgnored private let create: (RemoteHostClient, NewThreadCreation, [NativeImage], AgentID?) async throws -> AgentID
    @ObservationIgnored private var began = false
    @ObservationIgnored private var keptPrompt = NewThreadPromptDraft(defaults: .standard)
    /// One draft's creation id across taps: retrying the same draft reuses it, so a lost reply never duplicates the thread.
    @ObservationIgnored private var attemptIDs = CreationAttemptIDs()
    /// Each host's connection, so defaults that failed load again only on a new one.
    @ObservationIgnored private var sessions: [UUID: UUID] = [:]
    @ObservationIgnored private var defaultsSession: UUID?
    @ObservationIgnored private var catalogs: [UUID: UUID] = [:]
    /// A repo just added, until the host's state push brings it.
    @ObservationIgnored private var pendingSpace: SpaceID?
    /// The host and repo `branches` were read for.
    @ObservationIgnored private var branchesTarget: NewThreadBase.Target?

    init(hosts: MobileHosts, threads: ThreadStores, navigator: MobileNavigator, preferredHost: UUID?, context: AgentRef?, orchestrator: Bool = false,
         create: @escaping (RemoteHostClient, NewThreadCreation, [NativeImage], AgentID?) async throws -> AgentID = { client, creation, images, id in
             try await client.createAgent(
                 spaceID: creation.spaceID, cwd: creation.cwd, model: creation.model, thinking: creation.thinking,
                 initialPrompt: creation.initialPrompt, worktreeBranch: creation.worktreeBranch,
                 worktreeBase: creation.worktreeBase, worktreeFetchFirst: creation.worktreeFetchFirst,
                 initialImages: images, serviceTier: creation.serviceTier, agentID: id, thinkingPicked: creation.thinkingPicked)
         }) {
        self.hosts = hosts
        self.threads = threads
        self.navigator = navigator
        self.preferredHost = preferredHost
        self.context = context
        self.orchestrator = orchestrator
        self.create = !orchestrator ? create : { client, creation, images, id in
            guard let made = try await client.orchestrators(.start(OrchestratorStart(
                spaceID: creation.spaceID, prompt: creation.initialPrompt, images: images, model: creation.model,
                thinking: creation.thinking, agentID: id))) else { throw RemoteHostClientError.rejected(code: "protocol", message: "The Orchestrator didn’t start.") }
            return made
        }
    }

    // MARK: Derived

    var host: NewThreadHostInput? { inputs.first { $0.id == hostID } }
    var space: Space? { host?.spaces.first { $0.id == spaceID } }
    /// No space chosen, on a host that takes it: the thread works in a folder of its own there.
    var noSpace: Bool { spaceID == NewThreadRules.noSpace && host?.supportsNoSpace == true }
    /// The chips' and rows' name for where it works: the repo, or No space.
    var repoName: String? { noSpace ? NewThreadRules.noSpaceName : space?.name }
    var usesWorktree: Bool { draft.usesWorktree }

    var draft: NewThreadDraft {
        var defaults = defaults
        defaults.thinking = thinking
        var draft = NewThreadDraft(prompt: prompt, host: host, space: space, defaults: defaults, worktree: worktreeWanted && !orchestrator, branch: branch,
                       base: base, attachments: attachments.count, starting: starting)
        draft.pendingImports = pendingImports
        draft.noSpace = noSpace
        draft.speedOffered = speedOffered
        return draft
    }

    var blocker: NewThreadBlocker? { NewThreadRules.blocker(draft) }

    /// The phone's Send (DuoClosedNewThread): nothing blocks it and there's a prompt to send.
    var canSend: Bool { blocker == nil && modelBlocker == nil && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: Lifetime

    /// Starts following the hosts and picks where the thread runs.
    func begin() {
        guard !began else { return }
        began = true
        Self.active = self
        if prompt.isEmpty { prompt = keptPrompt.restored }
        track()
        chooseInitialTarget()
    }

    private func track() {
        let next = withObservationTracking {
            (hosts.hosts.map { host in
                NewThreadHostInput(id: host.id, name: host.name, phase: host.phase, capabilities: host.capabilities, state: host.threadState,
                                   lastSeen: host.lastSeen)
            }, Dictionary(hosts.hosts.compactMap { host in host.session.map { (host.id, $0) } }, uniquingKeysWith: { first, _ in first }),
             Dictionary(hosts.hosts.compactMap { host in host.modelCatalogID.map { (host.id, $0) } }, uniquingKeysWith: { first, _ in first }))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        sessions = next.1
        let previous = catalogs
        catalogs = next.2
        // A form parked while Settings signs in keeps its draft, model and thinking edits.
        if let hostID, defaults.ready, catalogs[hostID] != previous[hostID], let client = hosts.host(hostID)?.connectedClient {
            let requestID = defaults.requestID
            Task { await loadCatalog(client, hostID: hostID, requestID: requestID) }
        }
        guard next.0 != inputs else { return }
        inputs = next.0
        hostsChanged()
    }

    private func hostsChanged() {
        rebuildRows()
        guard let host else {
            chooseInitialTarget()
            return
        }
        if let pendingSpace, host.spaces.contains(where: { $0.id == pendingSpace }) { self.pendingSpace = nil }
        if space == nil, !noSpace, pendingSpace == nil || pendingSpace != spaceID, let first = Self.fallbackSpace(host) {
            spaceID = first
            rebuildRows()
            loadDefaults()
        }
        // A host that comes back (or a repo that arrives) gets its defaults once per connection.
        if host.phase.isConnected, !defaults.ready, !defaults.loading, space != nil || noSpace, sessions[host.id] != defaultsSession {
            loadDefaults()
        }
        refreshBase()
    }

    private func rebuildRows() {
        let hostRows = NewThreadRows.hosts(inputs, selected: hostID)
        if hostRows != self.hostRows { self.hostRows = hostRows }
        let repoRows = NewThreadRows.repos(inputs, host: hostID, space: spaceID)
        if repoRows != self.repoRows { self.repoRows = repoRows }
        filterRepos()
    }

    func setRepoQuery(_ query: String) {
        repoQuery = query
        filterRepos()
    }

    private func filterRepos() {
        let needle = repoQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let matches = needle.isEmpty ? repoRows : repoRows.filter {
            $0.name.lowercased().contains(needle) || $0.detail.lowercased().contains(needle)
        }
        if matches != repoMatches { repoMatches = matches }
    }

    /// The host asked for, else the thread on screen's, else the first connected host with a
    /// repo. With nothing connected, an offline host is still chosen so the form says why. The
    /// repo is the thread on screen's, else the one the host last worked in.
    private func chooseInitialTarget() {
        guard hostID == nil, !inputs.isEmpty else { return }
        let connected = inputs.filter(\.phase.isConnected)
        let wanted = [preferredHost, context?.host].compactMap { $0 }
        let pick = wanted.first { id in connected.contains { $0.id == id } }
            ?? connected.first { !$0.spaces.isEmpty }?.id
            ?? connected.first?.id
            ?? wanted.first { id in inputs.contains { $0.id == id } }
            ?? inputs.first?.id
        guard let pick else { return }
        hostID = pick
        let contextSpace = context?.host == pick ? hosts.agent(context!)?.spaceID : nil
        let input = inputs.first { $0.id == pick }
        let spaces = input?.spaces ?? []
        // A thread on screen with no space opens the form on No space, as on the Mac.
        let contextNoSpace = input?.supportsNoSpace == true && input?.state.spaces.first { $0.id == contextSpace }?.holdsThreads == true
        spaceID = contextNoSpace ? NewThreadRules.noSpace : spaces.first { $0.id == contextSpace }?.id ?? input.flatMap(Self.fallbackSpace)
        rebuildRows()
        loadDefaults()
        refreshBase()
    }

    /// The repo the host last worked in, else its first, else No space where it takes it.
    private static func fallbackSpace(_ host: NewThreadHostInput) -> SpaceID? {
        NewThreadRules.lastUsedSpace(host) ?? host.spaces.first?.id ?? (host.supportsNoSpace ? NewThreadRules.noSpace : nil)
    }

    // MARK: Choosing

    func choose(host id: UUID) {
        guard id != hostID, hostRows.first(where: { $0.id == id })?.selectable == true else { return }
        hostID = id
        if space == nil, !noSpace { spaceID = host.flatMap(Self.fallbackSpace) }
        errorText = nil
        rebuildRows()
        loadDefaults()
        refreshBase()
    }

    func choose(repo id: NewThreadRepoRow.ID) {
        if id.host != hostID {
            hostID = id.host
            spaceID = id.space
            errorText = nil
            rebuildRows()
            loadDefaults()
        } else {
            let changed = spaceID != id.space
            spaceID = id.space
            rebuildRows()
            if changed || (!defaults.ready && !defaults.loading) { loadDefaults() }
        }
        refreshBase()
    }

    func setWorktree(_ on: Bool) {
        worktreeWanted = on
        refreshBase()
    }

    func setBranch(_ value: String) { branch = value }

    func setBase(_ value: String) {
        base.base = value
        rankBranches()
    }

    /// Whether the base is chosen from the host's branches; an older host takes a typed name.
    var offersBranchList: Bool {
        hostID.flatMap { hosts.host($0)?.supports(RemoteProtocol.creationBranchesCapability) } ?? false
    }

    /// Reads the chosen repo's branches once per host and repo (the Mac's WorktreeBasePicker).
    func loadBranches() {
        guard let target = draft.baseTarget, branchesTarget != target || (branches == nil && branchesError != nil) else { return }
        branchesTarget = target
        branches = nil
        branchesError = nil
        rankBranches()
        guard let client = hosts.host(target.host)?.connectedClient else {
            branchesError = "\(host?.name ?? "The host") is offline."
            return
        }
        Task {
            do {
                let listed = try await client.creationBranches(spaceID: target.space)
                guard branchesTarget == target else { return }
                branches = listed
            } catch {
                guard branchesTarget == target else { return }
                branchesError = Self.message(error)
            }
            rankBranches()
        }
    }

    func setBranchQuery(_ query: String) {
        branchQuery = query
        rankBranches()
    }

    private func rankBranches() {
        let options = branches.map { changesBaseOptions($0, selected: base.base, query: branchQuery, includeCurrent: true) } ?? []
        if options != branchOptions { branchOptions = options }
    }

    func setFetchFirst(_ on: Bool) {
        base.fetchFirst = on
        resolveBase(fetch: on)
    }

    func setModel(_ id: String) {
        defaults.edit(model: id)
    }

    /// Why the form can't start on the model it holds, or that none is chosen; nil when it can, and while the host's answers are
    /// still to come. Nothing is ever picked in its place.
    var readiness: NewThreadReadiness? {
        guard defaults.ready else { return nil }
        let picked = defaults.modelEdited || startsOnPicked
        let choice = NewThreadReadiness.Choice(model: defaults.model, picked: picked,
                                               savedThinking: picked || defaults.thinkingEdited ? nil : defaults.thinking,
                                               requestedThinking: defaults.thinkingEdited ? defaults.thinking : nil)
        let current = hostID.flatMap { hosts.host($0)?.modelCatalogID }
        let fresh = verifiedCatalog != nil && verifiedCatalog == current
        return NewThreadReadiness(choice, listing: fresh ? models : nil, levels: thinkingLevels,
                                  host: host?.name ?? "the host", installs: false)
    }

    /// Why Send is off for the model, for its hint.
    var modelBlocker: String? { readiness?.blocker }

    /// What a button of the readiness card does. Those that fix a harness open its page in Settings, where the form's draft waits.
    func act(on action: NewThreadReadiness.Action) {
        switch action {
        // Settings' list, which names every harness: none is the one to set up.
        case .setUpHarnesses: openSettings(.root)
        case .signIn(let engine, _), .turnOn(let engine), .install(let engine): openSettings(engine)
        case .chooseModel, .chooseThinking: panel = .model
        case .use(let model):
            setModel(model)
            panel = nil
        case .tryAgain: Task { await retryModels() }
        }
    }

    /// Thinking is offered only for a model that takes a level (DESIGN › Composer); a catalog
    /// still loading, or one that does not know the model, keeps it. While no model is chosen there is none to set.
    var offersThinking: Bool { !thinkingLevels.isEmpty && readiness?.keepsChoice != false }

    /// The levels the host offers the chosen model before its pi starts (`ThinkingLevel.offered`).
    var thinkingLevels: [ThinkingLevel] {
        ThinkingLevel.offered(model: defaults.model, listing: models,
                              hostTakesAllLevels: hostID.flatMap { hosts.host($0)?.supports(RemoteProtocol.thinkingLevelsCapability) } ?? false)
    }

    /// The level the thread starts with: the chosen one, or the one pi would use for it.
    var thinking: ThinkingLevel { defaults.thinkingEdited ? defaults.thinking : defaults.thinking.clamped(to: thinkingLevels) }

    func setThinking(_ level: ThinkingLevel) {
        defaults.edit(thinking: level)
    }

    /// The tiers the chosen model offers, where the host takes a new thread's speed (`createAgentServiceTierCapability`).
    var serviceTiers: [ServiceTier] {
        guard hostID.flatMap({ hosts.host($0)?.supports(RemoteProtocol.createAgentServiceTierCapability) }) == true else { return [] }
        return models?.offeredServiceTiers(defaults.model.isEmpty ? hostDefaultModel : defaults.model) ?? []
    }

    /// Speed shows: the model offers a raised tier.
    var speedOffered: Bool { serviceTiers.count > 1 }

    func setServiceTier(_ tier: ServiceTier) {
        defaults.edit(serviceTier: tier)
    }

    var selectedHarness: AgentEngine? {
        NativeModelChoices.selectedHarness(pickerCurrent)
    }

    /// The picker's "Sign in to another provider…" or an empty harness's Open Settings: the form goes (it comes back on the next
    /// New thread, as it was), and Settings opens on the harness's page.
    func openSettings(_ engine: AgentEngine) { openSettings(SettingsPage.harness(engine).route(host: hostID)) }

    private func openSettings(_ route: SettingsRoute) {
        panel = nil
        Self.reclaimed = self
        navigator.dismissPresented()
        navigator.open(.settings(route))
    }

    func retry(host id: UUID) { hosts.retry(id) }

    // MARK: The host's answers

    /// The host's model and thinking for a new thread (`creationOptions`), then its catalog.
    func loadDefaults() {
        guard let hostID else { return }
        let requestID = defaults.begin(hostID: hostID)
        defaultsSession = sessions[hostID]
        // A new attempt replaces the last one's error; what still blocks Start says so itself.
        errorText = nil
        // The picker opens on what the host last listed while it is asked again.
        models = ComposerStates.shared.known[hostID]?.forNewThreads
        modelOptions = models?.models ?? []
        hostDefaultModel = nil
        spaceModel = nil
        verifiedCatalog = nil
        guard let host = hosts.host(hostID), let client = host.connectedClient, let spaceID else {
            defaults.fail(requestID: requestID)
            return
        }
        let read = UUID()
        catalogRequest = read
        let revision = host.modelCatalogID
        Task {
            do {
                async let optionsTask = client.creationOptions(spaceID: spaceID, cwd: nil, fetchFirst: nil)
                async let listingTask = try? ComposerStates.shared.read(host).forNewThreads
                let options = try await optionsTask
                let listing = await listingTask
                guard defaults.requestID == requestID, self.hostID == hostID else { return }
                if let listing, catalogRequest == read, host.connectedClient === client, host.modelCatalogID == revision {
                    verifiedCatalog = revision
                    modelOptions = listing.models
                    models = listing
                }
                defaults.apply(requestID: requestID, model: options.spaceModel ?? options.model, thinking: options.thinking,
                               serviceTier: options.serviceTier)
                hostDefaultModel = options.model
                spaceModel = options.spaceModel
                applyStartingModel(hostID: hostID)
                // If the host's catalog rotated while defaults loaded, verify the newer revision now.
                if host.connectedClient === client, host.modelCatalogID != revision {
                    await loadCatalog(client, hostID: hostID, requestID: requestID)
                }
            } catch {
                guard defaults.requestID == requestID else { return }
                defaults.fail(requestID: requestID)
                errorText = Self.message(error)
            }
        }
    }



    private func applyStartingModel(hostID: UUID) {
        guard !defaults.modelEdited else { return }
        let choice = LastNewThreadModel.starting(spaceModel: spaceModel, hostModel: hostDefaultModel, listing: models, host: hostID)
        startsOnPicked = choice.picked
        defaults.model = choice.model
    }

    /// The picker's Try again: the host asks the harnesses it couldn't read again.
    func retryModels() async {
        guard let hostID, let client = hosts.host(hostID)?.connectedClient else { return }
        await loadCatalog(client, hostID: hostID, requestID: defaults.requestID, retryFailed: true)
    }

    /// Keep cached rows visible but never admit a failed or superseded read.
    private func loadCatalog(_ client: RemoteHostClient, hostID: UUID, requestID: UUID, retryFailed: Bool = false) async {
        guard defaults.requestID == requestID, let host = hosts.host(hostID), host.connectedClient === client else { return }
        let read = UUID()
        catalogRequest = read
        verifiedCatalog = nil
        let revision = host.modelCatalogID
        guard let listing = try? await ComposerStates.shared.read(host, retryFailed: retryFailed).forNewThreads,
              defaults.requestID == requestID, self.hostID == hostID, catalogRequest == read,
              host.connectedClient === client, host.modelCatalogID == revision else { return }
        verifiedCatalog = revision
        // Someone is writing with a model on the chip: a list that arrives now doesn't change it.
        let settled = models != nil && !defaults.model.isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        modelOptions = listing.models
        models = listing
        if !settled { applyStartingModel(hostID: hostID) }
    }

    /// Resolves the worktree's base for the current target when it is not resolved for it yet.
    private func refreshBase() {
        guard draft.usesWorktree, let target = draft.baseTarget else { return }
        if branch.isEmpty { branch = NewThreadRules.generatedBranch() }
        if base.target != target { resolveBase(fetch: nil) }
    }

    /// Preview the base. The host fetches at Start when requested.
    func resolveBase(fetch: Bool?) {
        guard draft.usesWorktree, let target = draft.baseTarget else { return }
        let requestID = base.begin(target)
        errorText = nil
        guard let client = hosts.host(target.host)?.connectedClient else {
            base.fail(requestID: requestID)
            return
        }
        Task {
            do {
                let options = try await client.creationOptions(spaceID: target.space, cwd: target.cwd, fetchFirst: fetch)
                base.apply(requestID: requestID, options: options)
                rankBranches()
            } catch {
                guard base.requestID == requestID else { return }
                base.fail(requestID: requestID)
                errorText = Self.message(error)
            }
        }
    }

    // MARK: Attachments

    func add(_ attachment: NewThreadAttachment) {
        guard attachments.count < NativeImage.maxPerSend else { return }
        attachments.append(attachment)
    }

    func remove(attachment id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    // MARK: Start

    /// Creates the agent with its opening prompt and images in one request, then opens it
    /// only while the initiating presentation still owns completion.
    @discardableResult
    func start() -> Task<Void, Never>? {
        guard var creation = NewThreadRules.creation(draft, listing: models), let hostID, let client = hosts.host(hostID)?.connectedClient else { return nil }
        // The card says why; the prompt stays.
        guard defaults.ready, readiness == nil else { return nil }
        starting = true
        errorText = nil
        keptPrompt.send(prompt)
        let listed = creation.model
        if let listed { LastNewThreadModel.record(listed, host: hostID) }
        // A row of pi's says so to a host that finds its bare id on several harnesses.
        creation.model = listed.map { NewThreadReadiness.launchModel($0, listing: models) }
        // Only a level the person picked, and that the model is known to take, is held to.
        creation.thinkingPicked = defaults.thinkingEdited
        let images = attachments.map(\.image)
        let presentationID = navigator.presented?.id
        // A host that takes the phone's id for it adds the thread, and pushes it, before its checkout and pi are ready: it opens
        // then. An older host's opens at its answer.
        let chosen: AgentID?
        let taps: Int
        if client.supports(.createAgentID) {
            let attempt = attemptIDs.id(for: creation, images: images, host: hostID)
            (chosen, taps) = (attempt.0, attempt.1)
        } else {
            (chosen, taps) = (nil, 1)
        }
        var opened: AgentRef?
        func open(_ agentID: AgentID) {
            guard opened == nil else { return }
            let ref = AgentRef(host: hostID, agent: agentID)
            opened = ref
            // Sent: the next form starts empty.
            keptPrompt.opened()
            attemptIDs.opened()
            // The prompt shows while the host's pi starts, as the row the host's first snapshot carries.
            if let opening = OpeningPrompt(creation.initialPrompt, agentID: agentID) {
                threads.store(for: ref).preview(opening.preview(model: listed, thinking: creation.thinking?.rawValue))
            }
            starting = false
            guard let presentationID, navigator.presented?.id == presentationID else { return }
            navigator.dismissPresented()
            navigator.open(.thread(ref))
        }
        // ponytail: polls the host's state for the push, as the Mac does; a push waiter if this shows.
        let onPush = Task { [weak self] in
            guard let chosen else { return }
            while !Task.isCancelled, let self {
                if hosts.host(hostID)?.threadState.agents.contains(where: { $0.id == chosen }) == true { open(chosen); return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let sent = hosts.host(hostID)?.session
        return Task {
            defer { onPush.cancel() }
            do {
                open(try await create(client, creation, images, chosen))
            } catch {
                // The host goes on with a start whose answer was lost (the app went to the background): its state says how it ended.
                if let chosen, let lost = error as? RemoteHostClientError, lost.leavesOutcomeUnknown,
                   await UnansweredCreation.landed(look: { sight(of: chosen, on: hostID, sent: sent, lost: lost) }) {
                    open(chosen)
                    return
                }
                // An older host answers a retried id with `invalid` (taken): presence decides. A first
                // tap's `invalid` is malformed, and fails at once as before.
                if taps > 1, let chosen, let lost = error as? RemoteHostClientError, case .rejected("invalid", _) = lost,
                   await UnansweredCreation.landed(look: { sight(of: chosen, on: hostID, sent: sent, lost: lost) }) {
                    open(chosen)
                    return
                }
                errorText = Self.message(error)
                starting = false
                keptPrompt.failed(prompt)
                // The host turned it down on what it knows now: the list here may be older, and its card says how to fix it.
                await loadCatalog(client, hostID: hostID, requestID: defaults.requestID)
                // It opened, then failed to start (its checkout couldn't be made) and went: the form comes back with the draft,
                // unless the person went elsewhere.
                if let opened, navigator.selectedThread == opened || navigator.selectedThread == nil, navigator.presented == nil {
                    Self.reclaimed = self
                    NewThreadHooks.open(host: hostID, navigator: navigator)
                }
            }
        }
    }

    /// What the phone can tell of a thread it asked `hostID` for over the connection `sent`, which ended in `lost`.
    private func sight(of agentID: AgentID, on hostID: UUID, sent: UUID?, lost: RemoteHostClientError) -> UnansweredCreation.Sight {
        guard let host = hosts.host(hostID) else { return .hostGone }
        if case .failed(let failure) = host.phase, !failure.retries { return .hostGone }
        // The state kept from before a drop still lists what it listed then.
        guard host.phase == .connected, !lost.endedConnection || host.session != sent else { return .away(counts: hosts.foreground) }
        return UnansweredCreation.Sight(agentID, in: host.state)
    }

    // MARK: Repos

    func browseFolders() {
        guard let host, host.phase.isConnected, let client = hosts.host(host.id)?.connectedClient else { return }
        folders = NewThreadFolderBrowser(hostName: host.name, client: client)
    }

    /// Adds `path` as a space on the host and chooses it. The space arrives with the host's
    /// next state push.
    func addRepo(_ path: String) async -> Bool {
        guard let hostID, let client = hosts.host(hostID)?.connectedClient else { return false }
        do {
            let id = try await client.addSpace(path: path)
            guard self.hostID == hostID else { return true }
            if host?.spaces.contains(where: { $0.id == id }) != true { pendingSpace = id }
            spaceID = id
            rebuildRows()
            loadDefaults()
            refreshBase()
            return true
        } catch {
            folders?.errorText = Self.message(error)
            return false
        }
    }

    static func message(_ error: Error) -> String {
        if case RemoteHostClientError.rejected(_, let message) = error { return message }
        return String(describing: error)
    }
}
