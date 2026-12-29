import Foundation
import ShepherdCore
import ShepherdProtocol

/// An agent, or an automation's run, that couldn't start.
public struct AgentStartFailure: Error, CustomStringConvertible {
    public let message: String
    /// What a thread that keeps its place with this shows (`SessionServer.keepRefusedStart`).
    public let kind: NativeStartProblem.Kind
    /// Set only by unattended admission, before any opening could be delivered.
    var automationAdmission: AutomationStartup?
    public let cause: NativeStartCause?
    /// This host's own check refused the model that was asked for, before any thread was made (`SessionServer.resolveLaunch`).
    public let launchProblem: LaunchInventory.Problem?
    public init(message: String, kind: NativeStartProblem.Kind = .refused, cause: NativeStartCause? = nil,
                launchProblem: LaunchInventory.Problem? = nil) {
        self.message = message
        self.kind = kind
        self.cause = cause
        self.launchProblem = launchProblem
    }
    public var description: String { message }
}

extension AgentEngine {
    /// These adapters can omit effort. A host or space preference isn't evidence that
    /// this account's model accepts it. Other engines keep inherited defaults.
    func launchThinking(_ requested: ThinkingLevel?, inherited: ThinkingLevel?) -> ThinkingLevel? {
        switch self {
        case .codex, .muse, .claude: requested
        default: requested ?? inherited
        }
    }
}

/// What a new agent starts from: New thread (⌘N), a worktree, a design, an automation.
public struct NewAgentConfig: Sendable {
    public var spaceID: SpaceID
    public var workingDirectory: String
    public var reservedAgentID: AgentID?
    /// Host-only comparison, never a provider or permission selection.
    var deliveryScope: AutomationDeliveryScope?
    /// Post-commit Goal loop step delivery guard carried through delayed step startup.
    var stepDeliveryGuard: StepDeliveryGuard?
    /// Server-queue Stop/delete generation fence captured before async automation startup.
    var automationStopFence: AutomationStopFence?
    public var coordinatorFor: ProjectID?
    public var model: String?
    /// A caller's fallback (also used for previews), not evidence of an explicit pick.
    public var thinking: ThinkingLevel?
    /// A default that applies only when the resolved harness accepts inherited effort.
    public var inheritedThinking: ThinkingLevel?
    public var requestedThinking: ThinkingLevel?
    /// The thread had no level where it came from (a moved thread): it keeps none, and its harness decides, instead of `thinking`.
    public var leavesThinkingUnset = false
    /// Only the incoming conversation can prove resume, never the locally added move note.
    var resumesMovedPi = false
    /// The install's stamp of the moved conversation, revalidated where it is consumed. Nil unless `resumesMovedPi`.
    var movedResumeProof: PiResume?
    /// The authority the move's model check ran under, revalidated at commitment. Nil unless a named model was checked.
    var movedLaunchKey: LaunchProbes.Key?
    /// Set for a saved engine/picker identity, including a legacy bare Pi row.
    public var launchEngine: AgentEngine?
    /// A stated preference pins only an otherwise unqualified request.
    public var launchPreference: AgentEngine?
    /// A known parent's engine breaks ties; it never pins an account.
    public var launchParent: AgentEngine?
    public var initialPrompt: String?
    var openingReview: ReviewDispatch?
    /// Go to pi with the opening prompt (the New thread page's attachments).
    public var initialImages: [NativeImage] = []
    /// Design references send their opening message after the session starts.
    public var openingReferencesPending = false
    /// A caller-chosen starting name (worktree agents wear their branch
    /// leaf). Provisional like a prompt-derived name: pi's namer retitles it
    /// from the agent's first prompt when auto-naming is on.
    public var initialName: String?
    /// The branch of the git worktree this agent was created on, when
    /// Shepherd made one for it. Persisted on the agent so the sidebar can
    /// render it as a worktree of its space.
    public var worktreeBranch: String?
    /// The base the worktree branched from; the branch card compares against it.
    public var worktreeBase: String?
    /// Actual checkout path for imported worktrees whose directory name does
    /// not follow Shepherd's generated repo-branch convention.
    public var worktreePath: String?
    /// With no `worktreePath`, the host makes the worktree: on `worktreeBranch` as it is when true, else a
    /// new branch from `worktreeBase` (nil lets Settings ▸ Worktrees resolve one).
    public var worktreeBranchExists = false
    /// An automation's watch agent: spawned with SHEPHERD_AUTOMATION=1 so
    /// the panes extension withholds the automation_* tools (a watcher must
    /// never create watchers).
    public var isAutomation = false
    /// Resume an existing pi session (a forked subagent transcript already in the cwd's
    /// session directory) instead of a fresh one keyed by the agent id.
    public var piSessionID: String?
    /// The design this agent draws: it launches with the design tools, keeps its name (the
    /// design's), and has no row of its own in Recents.
    public var designID: DesignID?
    /// The speed it starts on; nil takes Settings ▸ Agents ▸ Speed for new threads.
    public var serviceTier: ServiceTier?
    /// A triggered automation's run thread (`Agent.automationOrigin`).
    public var automationOrigin: AutomationOrigin?
    /// A thread Fleet started for another Mac's work (`Agent.dispatchedFrom`).
    public var dispatchedFrom: DispatchedFrom?
    /// A thread another thread on this Mac started (`Agent.startedBy`).
    public var startedBy: StartedBy?
    var creationReceipt: Agent.CreationReceipt?
    /// The thread is an Orchestrator (`Agent.orchestrator`).
    public var orchestrator = false
    /// A thread another Mac moved here keeps what it was (`FleetMove.swift`).
    public var movedFrom: MovedFrom?
    /// A thread's side chat (`Agent.sideChatOf`): launched with read-only tools.
    public var sideChatOf: AgentID?
    public var nameIsFinal: Bool?
    public var pushMuted = false
    public var lastActiveAt: Double?

    public init(spaceID: SpaceID, workingDirectory: String, reservedAgentID: AgentID? = nil, coordinatorFor: ProjectID? = nil,
                model: String? = nil, thinking: ThinkingLevel?, inheritedThinking: ThinkingLevel? = nil,
                initialPrompt: String? = nil, initialImages: [NativeImage] = [],
                openingReferencesPending: Bool = false, initialName: String? = nil, worktreeBranch: String? = nil,
                worktreeBase: String? = nil, worktreePath: String? = nil, isAutomation: Bool = false,
                piSessionID: String? = nil, designID: DesignID? = nil, serviceTier: ServiceTier? = nil,
                automationOrigin: AutomationOrigin? = nil, requestedThinking: ThinkingLevel? = nil,
                launchEngine: AgentEngine? = nil, launchPreference: AgentEngine? = nil,
                launchParent: AgentEngine? = nil) {
        self.launchPreference = launchPreference
        self.launchParent = launchParent
        self.requestedThinking = requestedThinking
        self.launchEngine = launchEngine
        self.spaceID = spaceID
        self.workingDirectory = workingDirectory
        self.reservedAgentID = reservedAgentID
        self.coordinatorFor = coordinatorFor
        self.model = model
        self.thinking = thinking
        self.inheritedThinking = inheritedThinking
        self.initialPrompt = initialPrompt
        self.initialImages = initialImages
        self.openingReferencesPending = openingReferencesPending
        self.initialName = initialName
        self.worktreeBranch = worktreeBranch
        self.worktreeBase = worktreeBase
        self.worktreePath = worktreePath
        self.isAutomation = isAutomation
        self.piSessionID = piSessionID
        self.designID = designID
        self.serviceTier = serviceTier
        self.automationOrigin = automationOrigin
    }

    /// The name an agent wears until pi's namer proposes a real title: its
    /// opening prompt, collapsed to one line and truncated on a word boundary.
    /// ⌘N agents have no prompt, so they start as "New agent".
    public static func provisionalName(for prompt: String?) -> String {
        var text = prompt ?? ""
        if let command = GoalExtension.command(text) { text = command["text"] ?? "" }
        if text.hasPrefix("/shepherd-goal ") { return "New agent" }
        let flattened = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !flattened.isEmpty else { return "New agent" }
        let limit = 48
        guard flattened.count > limit else { return flattened }
        let clipped = flattened.prefix(limit)
        // Prefer cutting at the last space so the label never ends mid-word.
        let stem = clipped.lastIndex(of: " ").map { clipped[..<$0] } ?? clipped
        return stem.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The new agent, its tab, and the tab's one pane, placed after its space's last tab in `state`. A new agent is
    /// exactly its thread: terminals are the agent's to open (the panes extension) or the
    /// user's (⌘D, ⌘J); starting with one put an idle shell in front of every new agent.
    public func thread(id: AgentID, in state: ShepherdState, defaultServiceTier: ServiceTier) -> (agent: Agent, tab: ShepherdCore.Tab, pane: LeafPane) {
        let primary = LeafPane(cwd: (workingDirectory as NSString).expandingTildeInPath, agentID: id)
        let order = (state.tabs.filter { $0.spaceID == spaceID }.map(\.order).max() ?? -1) + 1
        let tab = ShepherdCore.Tab(spaceID: spaceID, order: order, layout: .leaf(primary))
        var agent = Agent(
            id: id,
            name: initialName ?? Self.provisionalName(for: initialPrompt),
            spaceID: spaceID,
            tabID: tab.id,
            paneID: primary.id,
            status: .idle,
            model: model,
            thinkingLevel: leavesThinkingUnset ? nil : thinking,
            // Provisional: pi's namer replaces it with a real title from the
            // agent's opening prompt, whether that prompt came from the sheet
            // or was typed into the TUI afterwards (⌘N). A design names itself.
            nameIsFinal: nameIsFinal ?? (designID != nil || coordinatorFor != nil),
            piSessionID: piSessionID,
            worktreeBranch: worktreeBranch,
            worktreeBase: worktreeBase,
            worktreePath: worktreePath,
            // A new agent leads its activity group.
            lastActiveAt: lastActiveAt ?? SessionServer.nowMilliseconds(),
            designID: designID,
            coordinatorFor: coordinatorFor,
            serviceTier: serviceTier ?? defaultServiceTier
        )
        agent.automationOrigin = automationOrigin
        agent.dispatchedFrom = dispatchedFrom
        agent.startedBy = startedBy
        agent.creationReceipt = creationReceipt
        if orchestrator { agent.orchestrator = OrchestratorLead() }
        agent.movedFrom = movedFrom
        agent.sideChatOf = sideChatOf
        agent.pushMuted = pushMuted
        return (agent, tab, primary)
    }
}
