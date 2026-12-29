import Foundation
import ShepherdCore
import ShepherdProtocol

// New thread on a remote host (the iOS client's creation flow): the rows its pickers show, the
// defaults and worktree base it loads from the host, what may block Start, and the createAgent
// request it sends. The rules mirror the Mac's New thread page (NewThreadModel.swift).

/// What New thread knows about one host.
public struct NewThreadHostInput: Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var phase: RemoteHostPhase
    public var capabilities: Set<String>
    public var state: ShepherdState
    /// When this device's connection to it last ended (`HostLastSeen`).
    public var lastSeen: Date?

    public init(id: UUID, name: String, phase: RemoteHostPhase, capabilities: Set<String>, state: ShepherdState,
                lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.phase = phase
        self.capabilities = capabilities
        self.state = state
        self.lastSeen = lastSeen
    }

    /// Spaces the user sees: not the hidden space automation runs live in.
    public var spaces: [Space] { state.spaces.filter { !$0.hidden } }

    /// Creating in a new worktree needs the host to resolve a base and to make worktrees.
    public var supportsWorktrees: Bool {
        capabilities.isSuperset(of: [RemoteProtocol.creationOptionsCapability, RemoteProtocol.worktreeActionsCapability])
    }

    /// The host must accept images atomically with creation, not in a later first send.
    public var supportsImages: Bool { capabilities.contains(RemoteProtocol.createAgentImagesCapability) }

    /// The host starts a thread with no space, in a folder of its own.
    public var supportsNoSpace: Bool { capabilities.contains(RemoteProtocol.createAgentNoSpaceCapability) }
}

/// A host in the Host list (Where it runs) and the iPad's Run on popover.
public struct NewThreadHostRow: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable { case connected, connecting, offline }

    public let id: UUID
    public let name: String
    public let status: Status
    /// "Connected · 2 threads running", "Connecting…", "Unreachable · last seen 7:12 AM".
    public let detail: String
    /// What this host cannot do from here, and why: an older Shepherd.
    public let limitation: String?
    public let selected: Bool

    /// Only a connected host can create anything.
    public var selectable: Bool { status == .connected }
    /// An offline host offers Retry in its row.
    public var offersRetry: Bool { status == .offline }
}

/// A repo in the Repo list: a space on the chosen host, then the spaces of the other connected
/// hosts (choosing one moves the thread to that host).
public struct NewThreadRepoRow: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let host: UUID
        public let space: SpaceID

        public init(host: UUID, space: SpaceID) {
            self.host = host
            self.space = space
        }
    }

    public let id: ID
    public let name: String
    /// The space's path for the chosen host's repos (`~/code/shepherd`), else "on build-01".
    public let detail: String
    public let selected: Bool
}

public enum NewThreadRows {
    public static func hosts(_ hosts: [NewThreadHostInput], selected: UUID?, now: Date = Date(),
                             calendar: Calendar = .current, locale: Locale = .current) -> [NewThreadHostRow] {
        hosts.map { host in
            let status: NewThreadHostRow.Status = switch host.phase {
            case .connected: .connected
            case .connecting: .connecting
            case .disconnected, .failed: .offline
            }
            var detail = detail(host, status: status)
            if status == .offline, let seen = host.lastSeen {
                detail += " · last seen " + HostLastSeen.short(seen, now: now, calendar: calendar, locale: locale)
            }
            return NewThreadHostRow(id: host.id, name: host.name, status: status, detail: detail,
                                    limitation: status == .connected ? NewThreadRules.limitation(host) : nil,
                                    selected: host.id == selected)
        }
    }

    public static func repos(_ hosts: [NewThreadHostInput], host selectedHost: UUID?, space selectedSpace: SpaceID?) -> [NewThreadRepoRow] {
        let chosen = hosts.first { $0.id == selectedHost }
        let others = hosts.filter { $0.id != selectedHost && $0.phase.isConnected }
        // No space comes first on each host that takes it, as on the Mac.
        let own = (chosen.flatMap { $0.supportsNoSpace ? $0 : nil }.map { host in
            [NewThreadRepoRow(id: .init(host: host.id, space: NewThreadRules.noSpace), name: NewThreadRules.noSpaceName,
                              detail: "Own scratch folder", selected: selectedSpace == NewThreadRules.noSpace)]
        } ?? []) + (chosen?.spaces ?? []).map { space in
            NewThreadRepoRow(id: .init(host: chosen!.id, space: space.id), name: space.name,
                             detail: NewThreadRules.abbreviatedPath(space.path), selected: space.id == selectedSpace)
        }
        let elsewhere = others.flatMap { host in
            (host.supportsNoSpace ? [NewThreadRepoRow(id: .init(host: host.id, space: NewThreadRules.noSpace), name: NewThreadRules.noSpaceName,
                                                      detail: "on \(host.name)", selected: false)] : [])
            + host.spaces.map { space in
                NewThreadRepoRow(id: .init(host: host.id, space: space.id), name: space.name, detail: "on \(host.name)", selected: false)
            }
        }
        return own + elsewhere
    }

    private static func detail(_ host: NewThreadHostInput, status: NewThreadHostRow.Status) -> String {
        switch status {
        case .connecting: return "Connecting…"
        case .offline: return host.phase.failure?.headline ?? "Unreachable"
        case .connected:
            let hidden = Set(host.state.spaces.filter { !$0.showsThreads }.map(\.id))
            let visible = host.state.agents.filter { !hidden.contains($0.spaceID) && !host.state.isDesignAgent($0) && $0.sideChatOf == nil }
            let running = visible.filter { $0.status == .working && !$0.isStarting }.count
            if running > 0 { return "Connected · \(running) \(running == 1 ? "thread" : "threads") running" }
            if visible.isEmpty { return "Connected" }
            return "Connected · \(visible.count) \(visible.count == 1 ? "thread" : "threads")"
        }
    }
}

/// A host's model and thinking for a new thread, from `creationOptions`. The user's edits
/// survive the answer when it is for the same host; a new host starts over. Only the newest
/// request lands.
public struct NewThreadDefaults: Equatable, Sendable {
    public private(set) var requestID = UUID()
    public private(set) var hostID: UUID?
    public private(set) var loading = false
    public private(set) var ready = false
    public var model = ""
    public var thinking: ThinkingLevel = .medium
    /// The speed the thread starts at, where its model offers a raised tier (`ModelListing.offeredServiceTiers`).
    public var serviceTier: ServiceTier = .standard
    public var modelEdited = false
    public var thinkingEdited = false
    public var speedEdited = false

    public init() {}

    /// Starts loading for `hostID`; the result goes to `apply` with the returned id.
    public mutating func begin(hostID: UUID) -> UUID {
        // Changing spaces and retrying both re-read creationOptions for the same draft.
        let sameTarget = self.hostID == hostID
        requestID = UUID()
        self.hostID = hostID
        if !sameTarget || !modelEdited { model = ""; modelEdited = false }
        if !sameTarget || !thinkingEdited { thinking = .medium; thinkingEdited = false }
        if !sameTarget || !speedEdited { serviceTier = .standard; speedEdited = false }
        loading = true
        ready = false
        return requestID
    }

    public mutating func apply(requestID: UUID, model: String?, thinking: ThinkingLevel, serviceTier: ServiceTier? = nil) {
        guard self.requestID == requestID else { return }
        if !modelEdited { self.model = model ?? "" }
        if !thinkingEdited { self.thinking = thinking }
        if !speedEdited { self.serviceTier = serviceTier ?? .standard }
        loading = false
        ready = true
    }

    public mutating func fail(requestID: UUID) {
        guard self.requestID == requestID else { return }
        loading = false
        ready = false
    }

    public mutating func edit(model: String) {
        self.model = model
        modelEdited = true
    }

    public mutating func edit(thinking: ThinkingLevel) {
        self.thinking = thinking
        thinkingEdited = true
    }

    public mutating func edit(serviceTier: ServiceTier) {
        self.serviceTier = serviceTier
        speedEdited = true
    }
}

/// The worktree's base, resolved on the host for one target (host, repo, directory). A new
/// target clears it; only the newest request lands.
public struct NewThreadBase: Equatable, Sendable {
    public struct Target: Hashable, Sendable {
        public var host: UUID
        public var space: SpaceID
        public var cwd: String

        public init(host: UUID, space: SpaceID, cwd: String) {
            self.host = host
            self.space = space
            self.cwd = cwd
        }
    }

    public private(set) var requestID = UUID()
    public private(set) var target: Target?
    public private(set) var resolving = false
    /// The base answered for `target`; the field may be edited after.
    public private(set) var resolved = false
    public var base = ""
    public private(set) var note = ""
    public var fetchFirst = false

    public init() {}

    /// Clears what was resolved for another target, and starts resolving this one.
    public mutating func begin(_ target: Target) -> UUID {
        if self.target != target {
            base = ""
            note = ""
            fetchFirst = false
            resolved = false
        }
        self.target = target
        requestID = UUID()
        resolving = true
        return requestID
    }

    public mutating func apply(requestID: UUID, options: RemoteCreationOptions) {
        guard self.requestID == requestID else { return }
        base = options.base
        note = options.note
        fetchFirst = options.fetchFirst
        resolved = true
        resolving = false
    }

    public mutating func fail(requestID: UUID) {
        guard self.requestID == requestID else { return }
        resolving = false
    }

    /// Resolved for `target` and not re-resolving.
    public func isReady(for target: Target?) -> Bool {
        target != nil && self.target == target && resolved && !resolving
    }
}

/// Everything New thread's Start depends on.
public struct NewThreadDraft: Equatable, Sendable {
    public var prompt: String
    public var host: NewThreadHostInput?
    public var space: Space?
    public var defaults: NewThreadDefaults
    public var worktree: Bool
    public var branch: String
    public var base: NewThreadBase
    public var attachments: Int
    public var starting: Bool
    public var pendingImports: Int = 0
    /// No space chosen: the thread works in a folder of its own on the host, never a worktree.
    public var noSpace = false
    /// The model offers a raised tier and the host takes a new thread's speed: Speed shows, and the creation carries it.
    public var speedOffered = false

    public init(prompt: String, host: NewThreadHostInput?, space: Space?, defaults: NewThreadDefaults, worktree: Bool,
                branch: String, base: NewThreadBase, attachments: Int = 0, starting: Bool = false) {
        self.prompt = prompt
        self.host = host
        self.space = space
        self.defaults = defaults
        self.worktree = worktree
        self.branch = branch
        self.base = base
        self.attachments = attachments
        self.starting = starting
    }

    /// The directory the agent starts in: the space's own.
    public var cwd: String? { space?.path }

    public var baseTarget: NewThreadBase.Target? {
        guard let host, let space else { return nil }
        return .init(host: host.id, space: space.id, cwd: space.path)
    }

    /// The worktree switch counts only where the host can make one, in a repo.
    public var usesWorktree: Bool { worktree && !noSpace && host?.supportsWorktrees == true }
}

/// Why Start is unavailable. Each says what to do.
public enum NewThreadBlocker: Equatable, Sendable {
    case starting
    case importingImages
    case noHost
    case hostOffline(String)
    case noRepo(String)
    case loadingDefaults(String)
    case defaultsFailed(String)
    case noBranch
    case resolvingBase(String)
    case baseUnresolved
    case imagesUnsupported(String)
    case imagesNeedPrompt

    public var message: String {
        switch self {
        case .starting: "Starting…"
        case .importingImages: "Adding images…"
        case .noHost: "Add a host in Settings to start a thread."
        case .hostOffline(let name): "\(name) is offline. Retry it, or choose another host."
        case .noRepo(let name): "Add a repo on \(name) to start a thread there."
        case .loadingDefaults(let name): "Loading \(name)'s defaults…"
        case .defaultsFailed(let name): "\(name)'s defaults didn't load. Try again."
        case .noBranch: "Name the worktree's branch."
        case .resolvingBase(let name): "Resolving the base on \(name)…"
        case .baseUnresolved: "Resolve the worktree's base first."
        case .imagesUnsupported(let name): "Update Shepherd on \(name) to send images."
        case .imagesNeedPrompt: "Add a prompt to send the images with."
        }
    }

    /// Waiting on the host, not on the user.
    public var isPending: Bool {
        switch self {
        case .starting, .importingImages, .loadingDefaults, .resolvingBase: true
        default: false
        }
    }
}

/// The createAgent request; attachments accompany its opening prompt.
public struct NewThreadCreation: Equatable, Sendable {
    public var spaceID: SpaceID
    public var cwd: String?
    public var model: String?
    public var thinking: ThinkingLevel?
    /// The prompt the host sends as the thread's first message (the Mac's opening prompt).
    public var initialPrompt: String?
    public var worktreeBranch: String?
    public var worktreeBase: String?
    public var worktreeFetchFirst: Bool?
    /// The speed it starts at; nil leaves the host's (a host before `createAgentServiceTierCapability`, or a model with no raised tier).
    public var serviceTier: ServiceTier? = nil
    /// The person picked `thinking`; otherwise it is a default the host fits to the model.
    public var thinkingPicked = false
    /// Local draft choices that may be delivered separately from the opening message.
    public var designReferences: [DesignReference] = []
    public var orchestrator = false
    public var worktreeBranchExists = false

    public init(spaceID: SpaceID, cwd: String?, model: String?, thinking: ThinkingLevel?, initialPrompt: String?,
                worktreeBranch: String?, worktreeBase: String?, worktreeFetchFirst: Bool?,
                serviceTier: ServiceTier? = nil, thinkingPicked: Bool = false) {
        self.spaceID = spaceID
        self.cwd = cwd
        self.model = model
        self.thinking = thinking
        self.initialPrompt = initialPrompt
        self.worktreeBranch = worktreeBranch
        self.worktreeBase = worktreeBase
        self.worktreeFetchFirst = worktreeFetchFirst
        self.serviceTier = serviceTier
        self.thinkingPicked = thinkingPicked
    }
}

/// What a New thread form watches on its target for model changes: the cached listing and its catalog revision.
/// A reconnect rotates the revision even when the listing reads the same, and the form re-verifies then instead of
/// sticking on "Couldn't verify" (as iOS `track()` does on catalog rotation).
public struct NewThreadModelsWatch: Equatable, Sendable {
    public var listing: ModelListing?
    public var revision: UUID?

    public init(listing: ModelListing?, revision: UUID?) {
        self.listing = listing
        self.revision = revision
    }
}

public enum NewThreadRules {
    /// The space id that asks a host for No space (`createAgentNoSpaceCapability`).
    public static let noSpace = SpaceID(rawValue: "")
    public static let noSpaceName = "No space"

    public static func blocker(_ draft: NewThreadDraft) -> NewThreadBlocker? {
        if draft.starting { return .starting }
        if draft.pendingImports > 0 { return .importingImages }
        guard let host = draft.host else { return .noHost }
        guard host.phase.isConnected else { return .hostOffline(host.name) }
        guard draft.space != nil || (draft.noSpace && host.supportsNoSpace) else { return .noRepo(host.name) }
        if draft.defaults.hostID != host.id || draft.defaults.loading { return .loadingDefaults(host.name) }
        if !draft.defaults.ready { return .defaultsFailed(host.name) }
        if draft.usesWorktree {
            if draft.branch.trimmingCharacters(in: .whitespaces).isEmpty { return .noBranch }
            if draft.base.resolving { return .resolvingBase(host.name) }
            if !draft.base.isReady(for: draft.baseTarget) { return .baseUnresolved }
        }
        if draft.attachments > 0 {
            if !host.supportsImages { return .imagesUnsupported(host.name) }
            if draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .imagesNeedPrompt }
        }
        return nil
    }

    /// The request Start sends, or nil while something blocks it. The prompt is trimmed and
    /// dropped when empty, and a blank model means the host's default, as on the Mac.
    public static func creation(_ draft: NewThreadDraft, listing: ModelListing? = nil) -> NewThreadCreation? {
        guard blocker(draft) == nil, let spaceID = draft.noSpace ? noSpace : draft.space?.id else { return nil }
        let model = draft.defaults.model.trimmingCharacters(in: .whitespaces)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktree = draft.usesWorktree
        let thinking: ThinkingLevel? = if let listing {
            listing.launchThinking(draft.defaults.thinking, model: model)
        } else {
            draft.defaults.thinking
        }
        return NewThreadCreation(
            spaceID: spaceID,
            cwd: draft.cwd,
            model: model.isEmpty ? nil : model,
            thinking: thinking,
            initialPrompt: prompt.isEmpty ? nil : prompt,
            worktreeBranch: worktree ? draft.branch.trimmingCharacters(in: .whitespaces) : nil,
            worktreeBase: worktree ? draft.base.base : nil,
            worktreeFetchFirst: worktree ? draft.base.fetchFirst : nil,
            serviceTier: draft.speedOffered ? draft.defaults.serviceTier : nil
        )
    }

    /// What a connected host cannot do from here, or nil when it can do everything New thread
    /// offers.
    public static func limitation(_ host: NewThreadHostInput) -> String? {
        switch (host.supportsWorktrees, host.supportsImages) {
        case (true, true): nil
        case (false, true): "Update Shepherd on \(host.name) to start threads in a new worktree."
        case (true, false): "Update Shepherd on \(host.name) to send images."
        case (false, false): "Update Shepherd on \(host.name) for new worktrees and images."
        }
    }

    /// The line beside Attach: where the thread will work.
    public static func worktreeSummary(repo: String?, worktree: Bool, noSpace: Bool = false) -> String {
        if noSpace { return "In its own scratch folder" }
        guard let repo else { return "Choose a repo" }
        return worktree ? "New worktree on \(repo)" : "In \(repo)'s checkout"
    }

    /// Compact worktree picker under the New thread card (DuoRedesignClosedNewThread): names the
    /// base branch without its remote ("New worktree from nightly").
    public static func worktreePickerLabel(repo: String?, worktree: Bool, base: String, noSpace: Bool = false) -> String {
        if noSpace { return "In its own scratch folder" }
        guard let repo else { return "Choose a repo" }
        guard worktree else { return "In \(repo)'s checkout" }
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        let branch = trimmed.hasPrefix("origin/") ? String(trimmed.dropFirst("origin/".count)) : trimmed
        return branch.isEmpty ? "New worktree" : "New worktree from \(branch)"
    }

    /// Under the New worktree switch: what the worktree keeps clean (the base's branch, without
    /// its remote).
    public static func worktreeCaption(base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        let branch = trimmed.hasPrefix("origin/") ? String(trimmed.dropFirst("origin/".count)) : trimmed
        return branch.isEmpty ? "Keeps the checkout clean. Merge it from Review." : "Keeps \(branch) clean. Merge it from Review."
    }

    /// The repo the host's most recently active thread works in, so a new thread starts where the
    /// last one did; nil when no thread of the host says when it last moved.
    public static func lastUsedSpace(_ host: NewThreadHostInput) -> SpaceID? {
        let offered = Set(host.spaces.map(\.id))
        return host.state.agents
            .filter { $0.lastActiveAt != nil && offered.contains($0.spaceID) && host.state.isSidebarThread($0) }
            .max { ($0.lastActiveAt ?? 0) < ($1.lastActiveAt ?? 0) }?.spaceID
    }

    /// A model id as a chip shows it: without its provider ("anthropic/claude-opus" →
    /// "claude-opus"); a blank id is the host's default.
    public static func shortModel(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "Default model" }
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    /// A home directory shown as `~` (`/Users/dev/code/app` → `~/code/app`).
    public static func abbreviatedPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        // "", "Users", "<name>", …
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home", !parts[2].isEmpty else { return path }
        let rest = parts.dropFirst(3).joined(separator: "/")
        return rest.isEmpty ? "~" : "~/" + rest
    }

    /// A disposable, readable branch (`agent/<adjective>-<noun>-<4 digits>`), as the Mac
    /// generates one. The suffix keeps repeat creations from colliding.
    public static func generatedBranch<R: RandomNumberGenerator>(using generator: inout R) -> String {
        let adjectives = [
            "calm", "brave", "quiet", "amber", "bright", "clever", "eager", "gentle",
            "lucid", "mellow", "noble", "rapid", "solid", "swift", "vivid", "warm",
        ]
        let nouns = [
            "stone", "river", "cedar", "comet", "ember", "falcon", "harbor", "lantern",
            "meadow", "otter", "pine", "quartz", "raven", "summit", "tide", "willow",
        ]
        let adjective = adjectives.randomElement(using: &generator)!
        let noun = nouns.randomElement(using: &generator)!
        let number = Int.random(in: 1000...9999, using: &generator)
        return "agent/\(adjective)-\(noun)-\(number)"
    }

    public static func generatedBranch() -> String {
        var generator = SystemRandomNumberGenerator()
        return generatedBranch(using: &generator)
    }
}

/// A host folder listing as the folder browser shows it (the Mac's directory picker rules).
public enum NewThreadFolders {
    /// Hidden folders only on request (or when the filter asks for them), narrowed by a fuzzy
    /// filter: prefix matches first, then subsequences, each by name.
    public static func visible(_ dirs: [String], filter: String, showHidden: Bool) -> [String] {
        let shown = dirs.filter { !$0.hasPrefix(".") }
        let all = showHidden || filter.hasPrefix(".") ? shown + dirs.filter { $0.hasPrefix(".") } : shown
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return all }
        return all
            .map { (name: $0, lowered: $0.lowercased()) }
            .filter { fuzzyMatches(query, in: $0.lowered) }
            .map { (name: $0.name, prefix: $0.lowered.hasPrefix(query)) }
            .sorted { lhs, rhs in
                if lhs.prefix != rhs.prefix { return lhs.prefix }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .map(\.name)
    }

    /// `query`'s characters appear in `candidate` in order (both lowercased).
    public static func fuzzyMatches(_ query: String, in candidate: String) -> Bool {
        var remaining = candidate[...]
        for character in query {
            guard let match = remaining.firstIndex(of: character) else { return false }
            remaining = remaining[remaining.index(after: match)...]
        }
        return true
    }

    /// A folder inside `path`.
    public static func child(_ name: String, of path: String) -> String {
        path.hasSuffix("/") ? path + name : path + "/" + name
    }
}

/// The model New thread last started a thread with on a host, kept on this device. Only where the host offers another
/// harness's models (`ModelListing.newThreadModels`): there a new thread opens on the model, and so the harness, the
/// last one used, since the host's default names one of pi's. A host with pi alone opens on its default, as ever.
public enum LastNewThreadModel {
    static func key(_ host: UUID?) -> String { "shepherd.newThread.lastModel." + (host?.uuidString ?? "local") }

    static func recentKey(_ host: UUID?) -> String { "shepherd.newThread.recentModels." + (host?.uuidString ?? "local") }

    /// How many the picker's Recent keeps.
    public static let recentLimit = 4

    public static func setOpening(_ model: String, host: UUID?, defaults: UserDefaults = .standard) {
        if model.isEmpty { defaults.removeObject(forKey: key(host)) }
        else { defaults.set(model, forKey: key(host)) }
    }

    public static func record(_ model: String, host: UUID?, defaults: UserDefaults = .standard) {
        guard !model.isEmpty else { return }
        setOpening(model, host: host, defaults: defaults)
        let recent = [model] + recent(host: host, defaults: defaults).filter { $0 != model }
        defaults.set(Array(recent.prefix(recentLimit)), forKey: recentKey(host))
    }

    /// The models new threads there started with, newest first, on any harness (a touch picker's Recent).
    public static func recent(host: UUID?, defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: recentKey(host)) ?? []
    }

    /// The model a form nobody has changed shows: the space's Startup model, the last one picked for a thread there while the host
    /// still offers it, the host's saved default, or, with none of those, that last one all the same. Only what somebody chose:
    /// never the first a harness lists. One that can't run now stays, and `NewThreadReadiness` says why. While the space's is
    /// still `spaceModelUnread` it names none, so a thread started then gets the host's choice for that space.
    public static func starting(spaceModel: String?, hostModel: String?, listing: ModelListing?, host: UUID?,
                                spaceModelUnread: Bool = false, defaults: UserDefaults = .standard) -> NewThreadReadiness.Choice {
        if spaceModelUnread { return .init(model: "", picked: false) }
        if let spaceModel, !spaceModel.isEmpty { return .init(model: spaceModel, picked: false) }
        let saved = NewThreadReadiness.Choice(model: hostModel ?? "", picked: false)
        guard let listing, listing.harnessProblems != nil || listing.newThreadModels != nil,
              let last = defaults.string(forKey: key(host)) else { return saved }
        let used = NewThreadReadiness.Choice(model: last, picked: true)
        // A host with pi alone opens on its default, as ever.
        if saved.model.isEmpty || (listing.newThreadModels != nil && listing.forNewThreads.models.contains(last)) { return used }
        return saved
    }
}
