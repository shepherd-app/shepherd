import Foundation
#if os(macOS)
import SystemConfiguration
#endif
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The sidebar as plain values (SHNavigation): destinations, status groups, Designs and footer. Derived once per change from
// This Mac's state and every connected host's, never in a view's body.

/// A page the main column shows in place of a thread.
public enum MainDestination: Hashable, CaseIterable, Sendable {
    /// NavNewThread: ⌘N or the first destination.
    case newThread
    /// NavDesigns (Settings ▸ Experiments ▸ Design tool).
    case designs
    /// DZStart: a new design's brief. The sidebar shows Designs selected.
    case newDesign
    /// DZSystem (More ▸ Design systems): a design system without an agent of its own. A system
    /// built from a repository shows as its build's layout instead.
    case designSystem
    /// NavAutomations.
    case automations
    /// Issues & PRs (PRReview, IssueReview, PRSidebarPinned): GitHub through the host's gh. The
    /// sidebar shows its list in place of the destinations and groups.
    case forge
    /// FleetA: the Macs paired with this one, their room and what
    /// was sent between them. The sidebar's Fleet corner and the palette's Open Fleet open it.
    case fleet
    /// A Project (ProjectLead boards): its Overview and conversation page, in the main column. Which
    /// project is `ShepherdViewModel.selectedLogicalProject`.
    case project
    /// Usage (UsageA2): what every Mac's threads spent, by harness, model and space.
    case usage
}

/// What a Needs you, Pinned or Recents row opens: an agent's thread, or a design (its canvas and
/// its agent's chat).
public enum SidebarRowID: Hashable, Sendable {
    case local(AgentID)
    case remote(RemoteAgentRef)
    case design(DesignID)
    /// A connected host's design whose agent is gone there: opening it has the host start one.
    case remoteDesign(RemoteDesignRef)
    /// Work this Mac sent that has no thread yet (placing, waiting for room, held): the dispatch's own row. Opening it shows the Fleet page,
    /// where the dispatch can be run here or cancelled.
    case dispatch(UUID)

    /// The dispatch a row names, when it has no thread.
    public var dispatchID: UUID? {
        if case .dispatch(let id) = self { return id }
        return nil
    }

    /// The agent the row names; nil for a design or a dispatch with no thread.
    public var agentID: AgentID? {
        switch self {
        case .local(let id): id
        case .remote(let ref): ref.agentID
        case .design, .remoteDesign, .dispatch: nil
        }
    }
}

/// One row of Needs you, Pinned or Recents, as the row draws it and its context menu needs it.
public struct SidebarListRow: Identifiable, Equatable {
    public let id: SidebarRowID
    public var title: String
    public var leading: SHSidebarRow.Leading
    public var accessory: SHSidebarRow.Accessory
    public var context: SHSidebarRow.ThreadContext?
    /// The project a thread is in, by identity: names and paths can repeat or differ for one project.
    struct ThreadSpace: Equatable {
        let host: UUID
        let id: SpaceID
        /// The repository's canonical key, the same on every Mac (`Space.repoKey`).
        let repoKey: String?

        /// Space ids belong to one host, so across hosts only a shared repository says two are the same project.
        func isSameProject(as other: ThreadSpace) -> Bool {
            host == other.host ? id == other.id : repoKey != nil && repoKey == other.repoKey
        }
    }
    var threadSpace: ThreadSpace?
    public var hasGoal = false
    public var selected = false
    /// One extra project level in the project sidebar, never in Activity.
    public var projectDepth = 0
    public var inChildProject: Bool { projectDepth > 0 }
    /// A thread the Activity sidebar can pin: not an automation run or a design. Only the
    /// Activity lists say so, so the project tree's menus offer no Pin.
    public var pinnable = false
    /// A pinned thread stays in Pinned, including while it waits on the user.
    public var pinned = false
    public var section: SidebarActivitySection = .recents
    /// An Orchestrator's row (`Agent.orchestrator`).
    public var orchestrator = false
    /// App-owned completion generation, unchanged by sends or repeated snapshots.
    public var completion: Int?
    /// A remote thread whose host is not connected: its last known state, dimmed, and its menu
    /// has nothing to offer until the host is back.
    public var offline = false
    /// The title, the worktree's branch and its pull request.
    public var help: String
    /// "Fix the login, worktree, running, on orbit"; ", pinned" follows a pinned thread's.
    public var accessibilityLabel: String
    /// A worktree agent: its menu offers Delete Worktree Agent.
    public let worktree: Bool
    /// A run of one of This Mac's automations: its menu offers Stop or Run Now.
    public let automation: AutomationID?
    /// That run is going (its menu offers Stop).
    public let automationLive: Bool
    /// A triggered automation's run thread: the space tree folds it under its automation.
    public var runGroup: AutomationID? = nil
    /// Activity folds it under this active automation's row in Automations.
    public var foldedUnder: AutomationKey? = nil
    /// This Mac's thread's pull request (`ShepherdViewModel.pullRequestLinks`).
    public var pullRequest: SHSidebarRow.Badge? = nil
    /// A thread the thread above it in this list started, here or on another Mac (`SidebarSent.arrange`): drawn a level in, with an elbow.
    public var fleetNested = false
    /// The vertical branch continues through this row to a sibling below it.
    public var continuesBranch = false
    public var hasBranch = false
    public var showsBranch: Bool { hasBranch && fold?.open != false }
    struct PastDisclosure: Equatable {
        let key: String
        let count: Int
        /// The sender whose settled threads it folds: the row it follows can be the last active child instead.
        let lead: SidebarRowID
    }
    var pastDisclosure: PastDisclosure?
    var pastKey: String?
    /// Cleared history on a quiet retained thread (`SidebarSentInfo.clearedQuiet`): the raw lists keep it for
    /// navigation, history and search, while `foldingSent` leaves it out of visible rows and counts.
    var clearedQuiet = false

    var sentSummary: String?
    /// Presentation only: retain the full sent summary for help and assistive technology.
    public var childHost: String?
    public var childStatus: SHSidebarRow.Subtitle?

    public var contextDescription: String {
        [childHost, context?.accessibilityValue].compactMap { $0 }.joined(separator: ", ")
    }

    public var displayedSubtitle: SHSidebarRow.Subtitle? {
        if section == .needsYou, subtitle?.text.hasPrefix("From ") == true { return nil }
        if let sentSummary {
            return showsBranch ? nil : .init(sentSummary)
        }
        if let childStatus { return childStatus }
        if !groupMember, let group, subtitle?.text == "In \(group.name)" { return nil }
        return subtitle
    }
    /// The thread that sent a nested row, at the top of its tree; nil for a row that isn't nested.
    public var sentRoot: SidebarRowID? = nil
    /// The second line: "3 sent · 1 back" on a sender, "mini · delivering" on a thread it sent, "sent by <thread>" on one that is back.
    public var subtitle: SHSidebarRow.Subtitle? = nil
    /// A sender of more than two threads folds them under its chevron (`SidebarSent`).
    public var fold: SidebarFold? = nil
    /// The thread's group (`Agent.group`), set on a thread the Activity lists can pin; its menu offers Remove from Group.
    public var group: ThreadGroup? = nil
    /// Drawn under its group's row in Groups or Pinned, a level in. Its Needs you row (a thread of a group that asks you) is not.
    public var groupMember = false
    public var isStarting = false

    public init(id: SidebarRowID, title: String, leading: SHSidebarRow.Leading, accessory: SHSidebarRow.Accessory, hasGoal: Bool = false,
                selected: Bool = false, projectDepth: Int = 0, pinnable: Bool = false, pinned: Bool = false,
                section: SidebarActivitySection = .recents, completion: Int? = nil, offline: Bool = false, help: String,
                accessibilityLabel: String, worktree: Bool, automation: AutomationID?, automationLive: Bool, isStarting: Bool = false,
                runGroup: AutomationID? = nil, foldedUnder: AutomationKey? = nil, pullRequest: SHSidebarRow.Badge? = nil,
                fleetNested: Bool = false, sentRoot: SidebarRowID? = nil, subtitle: SHSidebarRow.Subtitle? = nil, fold: SidebarFold? = nil) {
        self.id = id
        self.title = title
        self.leading = leading
        self.accessory = accessory
        self.hasGoal = hasGoal
        self.selected = selected
        self.projectDepth = projectDepth
        self.pinnable = pinnable
        self.pinned = pinned
        self.section = section
        self.completion = completion
        self.offline = offline
        self.help = help
        self.accessibilityLabel = accessibilityLabel
        self.worktree = worktree
        self.automation = automation
        self.automationLive = automationLive
        self.isStarting = isStarting
        self.runGroup = runGroup
        self.foldedUnder = foldedUnder
        self.pullRequest = pullRequest
        self.fleetNested = fleetNested
        self.sentRoot = sentRoot
        self.subtitle = subtitle
        self.fold = fold
    }
}

/// A sender's chevron, on a sender of more than two sent threads: where its open state is remembered (`ShepherdViewModel.collapsedProjects`, with
/// the other chevrons'), and whether it is open now (`[SidebarListRow].foldingSent`). Only selecting a nested thread reveals its sender.
public struct SidebarFold: Equatable {
    public let key: String
    public var open = false

    public init(key: String, open: Bool = false) {
        self.key = key
        self.open = open
    }
}

extension SidebarListRow {
    /// Compare the thread on screen, not the keyboard cursor painted as selected.
    public func activate(isCurrent: Bool, select: () -> Void, toggle: (String) -> Void) {
        if isCurrent, let fold { toggle(fold.key) }
        else { select() }
    }
}

extension [SidebarListRow] {
    /// The rows with each sender's fold set from `open` (the remembered keys): the threads under a closed sender, past
    /// threads under a closed disclosure, and cleared quiet threads (open or closed) are left out.
    public func foldingSent(open: Set<String>) -> [SidebarListRow] {
        guard contains(where: { $0.fold != nil || $0.pastKey != nil || $0.clearedQuiet }) else { return self }
        var closed: Set<SidebarRowID> = []
        var rows: [SidebarListRow] = []
        for var row in self {
            if row.clearedQuiet { continue }
            if var fold = row.fold {
                fold.open = open.contains(fold.key)
                row.fold = fold
                if !fold.open { closed.insert(row.id) }
            }
            if let root = row.sentRoot, closed.contains(root) { continue }
            if let key = row.pastKey, !open.contains(key) { continue }
            rows.append(row)
        }
        return rows
    }
}

/// An active automation's row in Activity's Automations group (the user's request: one row per automation, as Designs
/// and Projects list theirs): This Mac's or a connected host's enabled schedule or GitHub automation, or a manual
/// one while its watcher's run is live. Its run threads fold under it.
public struct SidebarAutomation: Identifiable, Equatable {
    public let key: AutomationKey
    public let name: String
    /// "2 running", "asked you", "paused", "next 09:00", "watching".
    public let word: String
    public let tone: AgentState?
    /// A run asks you (it is in Needs you too).
    public let attention: Bool
    public let unread: Int
    /// A schedule or GitHub trigger starts its runs (its menu offers Pause or Resume trigger).
    public let triggered: Bool
    /// Its trigger is paused, by the user or an error (Resume trigger).
    public let paused: Bool
    /// A manual automation's watcher run is live (Stop).
    public let live: Bool
    /// A Project owns it: its Project's settings change it.
    public let project: Bool
    /// Run threads folded under it.
    public let runs: Int
    public let help: String
    public let accessibilityLabel: String
    public var selected = false
    /// A Goal loop whose cycle waits on your Pick: it has a second row in Needs you.
    public var waitsOnPick = false
    /// That second row, in Needs you: a tap opens the pick.
    public var pick = false

    public var id: AutomationKey { key }

    public init(key: AutomationKey, name: String, word: String, tone: AgentState?, attention: Bool, unread: Int, triggered: Bool,
                paused: Bool, live: Bool, project: Bool, runs: Int, help: String, accessibilityLabel: String, selected: Bool = false) {
        self.key = key
        self.name = name
        self.word = word
        self.tone = tone
        self.attention = attention
        self.unread = unread
        self.triggered = triggered
        self.paused = paused
        self.live = live
        self.project = project
        self.runs = runs
        self.help = help
        self.accessibilityLabel = accessibilityLabel
        self.selected = selected
    }
}

/// What an active automation's runs add up to while the lists are derived.
public struct AutomationTally {
    public let automation: Automation
    /// 0 for This Mac, then each host in order.
    public let host: Int
    public let hostName: String?
    public var running = 0
    public var asking = false
    /// A manual automation's watcher run is live.
    public var live = false
    public var latest: Double = -1
    public var runs = 0

    public init(automation: Automation, host: Int, hostName: String?) {
        self.automation = automation
        self.host = host
        self.hostName = hostName
    }

    /// Asking you, then running, then the rest.
    public var rank: Int { asking ? 0 : running > 0 || live ? 1 : 2 }
}

extension Automation {
    /// On, with a schedule or GitHub trigger that starts its runs (a Project's own fire into the Project instead).
    public var activeTrigger: Bool { enabled && isTriggered && projectID == nil }
}

/// Activity groups in display order, before selection and ⌘-digit hints are applied.
public struct SidebarLists: Equatable {
    public init() {}

    /// This device's order of the sections; everything that walks them (`sections`) follows it.
    public var order = SidebarSectionOrder()
    /// Unpinned threads waiting on the user, most recently active first.
    public var needsYou: [SidebarListRow] = []
    /// The threads the user pinned, in the order they pinned them (oldest first).
    public var pinned: [SidebarListRow] = []
    public var working: [SidebarListRow] = []
    /// Finished, unseen threads; reading one keeps it here until another thread opens.
    public var done: [SidebarListRow] = []
    /// Idle and seen threads, most recently active first (`Agent.lastActiveAt`).
    public var recents: [SidebarListRow] = []
    public var designs: [SidebarListRow] = []
    /// Orchestrators, oldest first, so the list holds still while they work.
    public var orchestrators: [SidebarListRow] = []
    /// The run threads folded under an active automation (`foldedUnder`), in `automationRows` order and most recently
    /// active first under each; one waiting on you is in Needs you instead.
    public var automations: [SidebarListRow] = []
    /// Active automations: a run asking you first, then running, then the rest by their latest run, then by name.
    public var automationRows: [SidebarAutomation] = []
    /// Thread groups (Settings ▸ Experiments ▸ Thread groups), the group of the most recently active thread first. Their threads are in no
    /// other group, but for one that asks you, which is in Needs you too.
    public var groups: [SidebarThreadGroup] = []
    /// The groups with a pinned thread: the whole group is in Pinned, after the pinned threads; one of its threads that asks you is in Needs you too.
    public var pinnedGroups: [SidebarThreadGroup] = []
    /// Every row once, Needs you's first and the rest most recently active first, pinned or
    /// not: what a launch shows and the New thread page's Continue card read. Unmarked, as derived.
    public var activity: [SidebarListRow] = []
    /// Next and Review Next read the whole sidebar.
    public var supervisionQueues = SupervisionQueues<SidebarRowID>(blocked: [], unseenDone: [])

    public var all: [SidebarListRow] { sections.flatMap(\.rows) }

    /// Look through the unfolded lists, including a child's second appearance outside Needs you.
    /// Only explicit child navigation opens folds. Don't seed an open key for a small branch
    /// without a chevron, or it would expand by itself when another worker starts.
    public func sentFoldsToReveal(for id: SidebarRowID) -> [String] {
        let rows = all
        guard let child = rows.first(where: { $0.id == id && $0.sentRoot != nil }),
              let root = child.sentRoot else { return [] }
        let parentKey = rows.first { $0.id == root }?.fold?.key
        return [parentKey, child.pastKey].compactMap { $0 }
    }

    /// The threads an Orchestrator runs. Read from the drawn rows: `activity` is from before they nest, so its rows don't say.
    public var dispatchedByOrchestrators: Set<SidebarRowID> {
        let leads = Set(orchestrators.filter(\.orchestrator).map(\.id))
        return Set(orchestrators.filter { $0.sentRoot.map(leads.contains) ?? false }.map(\.id))
    }

    /// Needs you, Designs, Automations and thread groups have no digit; folded groups and the threads under a closed sender have no
    /// visible hint or target. The badges and ⌘1–9 both read this.
    public var shortcutRows: [SidebarListRow] { shortcutRows(collapsed: []) }

    public func shortcutRows(collapsed: Set<SidebarActivitySection>, openFolds: Set<String> = []) -> [SidebarListRow] {
        sections.filter { ![.needsYou, .designs, .automations, .groups].contains($0.section) && !collapsed.contains($0.section) }
            .flatMap { $0.rows.foldingSent(open: openFolds) }.filter { $0.id.dispatchID == nil && !$0.groupMember }
    }

    public func presented(selected: SidebarRowID?, shortcuts: Bool,
                   collapsed: Set<SidebarActivitySection> = [], openFolds: Set<String> = []) -> SidebarLists {
        var lists = self
        for path in [\SidebarLists.pinned, \.orchestrators, \.needsYou, \.working, \.done, \.recents] {
            lists[keyPath: path] = lists[keyPath: path].foldingSent(open: openFolds)
        }
        let digits = shortcuts ? Dictionary(uniqueKeysWithValues: lists.shortcutRows(collapsed: collapsed, openFolds: openFolds).prefix(9).enumerated()
            .map { ($0.element.id, "⌘\($0.offset + 1)") }) : [:]
        for path in [\SidebarLists.pinned, \.orchestrators, \.needsYou, \.working, \.done, \.recents, \.designs, \.automations] {
            for index in lists[keyPath: path].indices {
                let id = lists[keyPath: path][index].id
                lists[keyPath: path][index].selected = id == selected
                if let digit = digits[id] { lists[keyPath: path][index].accessory = .shortcut(digit) }
            }
        }
        for path in [\SidebarLists.groups, \.pinnedGroups] {
            for group in lists[keyPath: path].indices {
                for index in lists[keyPath: path][group].rows.indices {
                    lists[keyPath: path][group].rows[index].selected = lists[keyPath: path][group].rows[index].id == selected
                }
            }
        }
        return lists
    }
}

/// What the sidebar's lists are derived from: This Mac's state, and each connected host's.
public struct SidebarSource: Equatable {
    public struct Host: Equatable {
        public var id: UUID
        public var name: String
        public var state: ShepherdState
        /// Not connected: `state` is what it last sent this launch.
        public var offline = false
        /// The Mac's fleet host id (`helloOk.hostID`), which `DispatchedFrom.hostID` names; nil before it has said it.
        public var fleetID: UUID?

        public init(id: UUID, name: String, state: ShepherdState, offline: Bool = false, fleetID: UUID? = nil) {
            self.id = id
            self.name = name
            self.state = state
            self.offline = offline
            self.fleetID = fleetID
        }
    }

    public var local: ShepherdState
    /// This Mac's own fleet host id, for a thread whose sender is one of This Mac's.
    public var localFleetID: UUID?
    public var openingTurns: Set<AgentID> = []
    public var completions: [SidebarRowID: SidebarCompletions.Record] = [:]
    /// This Mac's agents whose last turn ended in an error.
    public var failedTurns: Set<AgentID> = []
    /// This Mac's agents whose pi stopped (before it served or on its own after), waiting for Retry.
    public var cannotStart: Set<AgentID> = []
    /// Of those, the ones whose harness had served and then stopped on its own.
    public var stoppedUnexpectedly: Set<AgentID> = []
    /// Of those, the ones that stopped because nothing signs in for their model: Needs you.
    public var notSignedIn: Set<AgentID> = []
    /// When each of This Mac's agents entered its status: a running row's elapsed time.
    public var statusSince: [AgentID: Date] = [:]
    /// Each automation's latest run while it is open, or ended unsettled with its agent kept (`AutomationRun.isLive`).
    public var openRuns: [AutomationID: AutomationRun] = [:]
    /// This Mac's triggered run threads nobody opened since they settled or asked.
    public var unreadRuns: Set<AgentID> = []
    /// This Mac's triggered automations whose trigger is paused (or all are).
    public var pausedAutomations: Set<AutomationID> = []
    /// Every host's trigger status as last read (This Mac's under `PageHost.localID`).
    public var triggerStatuses: [AutomationKey: AutomationTriggerStatus] = [:]
    /// Each Goal loop's newest cycle as last read: its row says
    /// what the cycle is on ("pick", "building"), and a waiting Pick is in Needs you.
    public var loopCycles: [AutomationKey: LoopCycle] = [:]
    /// Pause all triggers on This Mac.
    public var triggersAllPaused = false
    /// Runs not opened since they settled or asked, by automation, as each host's run log was last read.
    public var unreadRunCounts: [AutomationKey: Int] = [:]
    /// Each host's automations' latest run as last read (absent until the Automations page reads them).
    public var hostRuns: [AutomationKey: AutomationRun] = [:]
    /// Every configured host, in configured order; one that is offline lists what it last sent.
    public var hosts: [Host] = []
    /// A thread of another Mac names that Mac. False where there is only one machine to name (an iPhone or iPad paired with one Mac): the
    /// host's own name says nothing there, and its rows end as This Mac's do, with their time or state.
    public var namesHosts = true
    /// Settings ▸ Experiments ▸ Design tool: This Mac's designs have their own group. Their agents
    /// never are: a design's chat is its agent's thread.
    public var designs = false
    /// Settings ▸ Experiments ▸ Thread groups: grouped threads are listed under their group. Off, a thread's group is kept and not shown.
    public var threadGroups = false
    /// This Mac's spaces whose folder is gone (moved, renamed or deleted): no new threads.
    public var missingSpaces: Set<SpaceID> = []
    /// This Mac's threads' pull requests.
    public var pullRequests: [AgentID: SidebarPullRequest] = [:]
    /// What this Mac sent to others: the dispatches that are on their way or going, and what sentences about them need.
    public var fleet = SidebarFleet()

    public init(local: ShepherdState, localFleetID: UUID? = nil, openingTurns: Set<AgentID> = [],
                completions: [SidebarRowID: SidebarCompletions.Record] = [:], failedTurns: Set<AgentID> = [],
                cannotStart: Set<AgentID> = [], stoppedUnexpectedly: Set<AgentID> = [], notSignedIn: Set<AgentID> = [],
                statusSince: [AgentID: Date] = [:], openRuns: [AutomationID: AutomationRun] = [:], unreadRuns: Set<AgentID> = [],
                pausedAutomations: Set<AutomationID> = [], triggerStatuses: [AutomationKey: AutomationTriggerStatus] = [:],
                triggersAllPaused: Bool = false, unreadRunCounts: [AutomationKey: Int] = [:],
                hostRuns: [AutomationKey: AutomationRun] = [:], hosts: [Host] = [], designs: Bool = false,
                missingSpaces: Set<SpaceID> = [], pullRequests: [AgentID: SidebarPullRequest] = [:], fleet: SidebarFleet = SidebarFleet()) {
        self.local = local
        self.localFleetID = localFleetID
        self.openingTurns = openingTurns
        self.completions = completions
        self.failedTurns = failedTurns
        self.cannotStart = cannotStart
        self.stoppedUnexpectedly = stoppedUnexpectedly
        self.notSignedIn = notSignedIn
        self.statusSince = statusSince
        self.openRuns = openRuns
        self.unreadRuns = unreadRuns
        self.pausedAutomations = pausedAutomations
        self.triggerStatuses = triggerStatuses
        self.triggersAllPaused = triggersAllPaused
        self.unreadRunCounts = unreadRunCounts
        self.hostRuns = hostRuns
        self.hosts = hosts
        self.designs = designs
        self.missingSpaces = missingSpaces
        self.pullRequests = pullRequests
        self.fleet = fleet
    }

    /// The parents with a child still at work (not finished, not paused): all the sidebar reads of the child rows, so a
    /// running child's progress (turns, tokens, its last activity) changes nothing it derives.
    public static func liveParents(_ rows: [AgentID: [ChildRun]]) -> Set<AgentID> {
        Set(rows.compactMap { parent, children in
            children.contains { !$0.isTerminal && $0.paused != true } ? parent : nil
        })
    }

    /// Child work affects sidebar presentation, never the parent's actual turn status. Ignore tab
    /// layout and keep only whether each checkout has changes: Review Next needs that flag, not the
    /// exact file count.
    public static func presentationState(_ state: ShepherdState, liveParents: Set<AgentID>) -> ShepherdState {
        var state = state
        state.tabs = []
        for index in state.agents.indices {
            let agent = state.agents[index]
            if let checkout = agent.checkout {
                state.agents[index].checkout = checkout.changedFiles > 0 ? AgentCheckout(branch: "", changedFiles: 1) : nil
            }
            if (agent.status == .idle || agent.status == .done), liveParents.contains(agent.id) {
                state.agents[index].status = .working
            }
        }
        return state
    }
}

/// `SidebarSource.presentationState` of one host's state, kept while its inputs are the ones it was derived from. Every
/// sidebar reader builds the source, and the state it copies is per agent, so each read of an unchanged state would copy the
/// whole agent list again; one derivation per change serves them all, and the lists and tree caches then compare the same buffers.
public struct SidebarPresentationSlot {
    private var last: (state: ShepherdState, liveParents: Set<AgentID>, presented: ShepherdState)?
    /// How many times the state was derived, not served from the last derivation.
    public private(set) var derivations = 0

    public init() {}

    public mutating func presentationState(_ state: ShepherdState, liveParents: Set<AgentID>) -> ShepherdState {
        if let last, last.state == state, last.liveParents == liveParents { return last.presented }
        let presented = SidebarSource.presentationState(state, liveParents: liveParents)
        derivations += 1
        last = (state, liveParents, presented)
        return presented
    }
}

/// A thread group as Groups and Pinned list it: its threads from every Mac, the ones asking you first, then the most recently active.
public struct SidebarThreadGroup: Identifiable, Equatable {
    public let id: String
    /// The name its most recently active thread carries (a rename reaches each thread's Mac).
    public var name: String
    public var rows: [SidebarListRow]

    public init(id: String, name: String, rows: [SidebarListRow]) {
        self.id = id
        self.name = name
        self.rows = rows
    }

    public var group: ThreadGroup { ThreadGroup(id: id, name: name) }
    /// Its threads that ask you.
    public var asking: Int { rows.count { $0.section == .needsYou } }
    /// Remembered while the group is folded (`ShepherdViewModel.collapsedProjects`, with the other chevrons'); a group is open by default.
    public var foldKey: String { "group.closed:" + id }
    /// "1 asks you", else how many threads it has.
    public var word: String { asking > 0 ? "\(asking) asks you" : "\(rows.count)" }
}

/// The threads this Mac started on other Macs, as the sidebar reads them (`FleetPageModel.sidebarFleet`).
public struct SidebarFleet: Equatable {
    /// Every dispatch but a move, newest first (a move is its thread's own card).
    public var records: [FleetDispatchRecord] = []
    /// This Mac and its peers by fleet id: a dispatch names the Mac it asked for by id.
    public var macs: [UUID: String] = [:]
    /// Failed threads the person deleted on this Mac: not drawn (`ShepherdViewModel.dismissedDispatches`).
    public var dismissed: Set<UUID> = []

    public init(records: [FleetDispatchRecord] = [], macs: [UUID: String] = [:], dismissed: Set<UUID> = []) {
        self.records = records
        self.macs = macs
        self.dismissed = dismissed
    }

    public func record(_ id: UUID) -> FleetDispatchRecord? { records.first { $0.id == id } }
}

public enum SidebarDerivation {
    private typealias Entry = (row: SidebarListRow, pin: PinnedThread?, needsYou: Bool)
    /// An entry's place in the sort: most recently active first (see `lists`). Kept apart from the entries so sorting moves
    /// these small keys, never whole rows.
    private typealias EntryKey = (key: Double, host: Int, index: Int)

    /// Exclusive activity groups. The same source, pins and seen generations give the same lists.
    @MainActor public static func lists(_ source: SidebarSource, pins: SidebarPins = SidebarPins(),
                                seen: [SidebarRowID: Int] = [:]) -> SidebarLists {
        SHRenderProbe.tick("sidebar.lists")
        let pinned = Set(pins.threads)
        var entries: [Entry] = []
        var entryKeys: [EntryKey] = []
        /// Each sent thread's place: where it came from and where it is (`SidebarSent.arrange`).
        var sent: [SidebarRowID: SidebarSentInfo] = [:]
        /// The dispatches a thread is drawn for.
        var sentThreads: Set<UUID> = []
        /// A thread's entry, marked for pinning; `pin` is nil for what is never pinned (an
        /// automation's run, a design). Only a pinned thread keeps its pin on the entry.
        func appendEntry(_ row: SidebarListRow, _ pin: PinnedThread?, needsYou: Bool, key: Double, host: Int, index: Int) {
            var row = row
            if row.completion != nil {
                let completion = source.completions[row.id]
                row.completion = completion?.generation ?? 1
                if case .local(let id) = row.id, !source.failedTurns.contains(id) {
                    let settled = row.automation.flatMap { source.openRuns[$0] }
                        .flatMap { $0.agentID == id ? $0.settledAt : nil }
                    let milliseconds = completion?.completedAt ?? (key >= 0 ? key : nil)
                        ?? settled.map { $0 * 1000 } ?? source.statusSince[id].map { $0.timeIntervalSince1970 * 1000 }
                    if let milliseconds { row.accessory = .age(since: Date(timeIntervalSince1970: milliseconds / 1000)) }
                } else if case .remote = row.id, !source.namesHosts, row.accessory == .none {
                    // The one Mac's finished thread says when, as This Mac's own do.
                    let milliseconds = completion?.completedAt ?? (key >= 0 ? key : nil)
                    if let milliseconds { row.accessory = .age(since: Date(timeIntervalSince1970: milliseconds / 1000)) }
                }
            }
            var kept: PinnedThread?
            if let pin {
                row.pinnable = true
                if pinned.contains(pin) {
                    row.pinned = true
                    row.accessibilityLabel += ", pinned"
                    kept = pin
                }
            }
            entries.append((row, kept, needsYou))
            entryKeys.append((key, host, index))
        }
        let localRuns = Dictionary(source.local.automations.compactMap { automation in
            automation.agentID.map { ($0, automation) }
        }, uniquingKeysWith: { first, _ in first })
        let localAutomations = Dictionary(source.local.automations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let designs = Set(source.local.designs.map(\.id))
        // The designs a row stands for already. Every Mac of a fleet holds the same designs under the same IDs
        // (`fleet.designs.v2`), so another Mac's copy of one This Mac (or an earlier host) holds is not listed again.
        var listedDesigns = designs
        // Active automations, each with what its runs add up to: the Automations group's rows.
        var tallies: [AutomationKey: AutomationTally] = [:]
        /// A run of an active automation: it folds under the automation's row unless it waits on you.
        func tally(_ row: inout SidebarListRow, _ parent: Automation, host: UUID, hostIndex: Int, hostName: String?,
                   agent: Agent, running: Bool, watcher: Bool, needsYou: Bool) {
            let key = AutomationKey(host: host, automation: parent.id)
            var tally = tallies[key] ?? AutomationTally(automation: parent, host: hostIndex, hostName: hostName)
            if running { tally.running += 1 }
            if agent.status == .blocked { tally.asking = true }
            if watcher { tally.live = true }
            tally.latest = max(tally.latest, agent.lastActiveAt ?? -1)
            if !needsYou {
                row.foldedUnder = key
                row.section = .automations
                tally.runs += 1
            }
            tallies[key] = tally
        }
        // Space IDs belong to a host. Never display reserved backing folders as user spaces.
        func names(_ spaces: [Space]) -> [SpaceID: String] {
            Dictionary(spaces.lazy.filter { !$0.hidden }.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        }
        func repos(_ spaces: [Space]) -> [SpaceID: String] {
            Dictionary(spaces.lazy.compactMap { space in space.repoKey.map { (space.id, $0) } }, uniquingKeysWith: { first, _ in first })
        }
        let localNames = names(source.local.spaces)
        let localRepos = repos(source.local.spaces)
        let workers = source.local.projectWorkerIDs
        for (index, agent) in source.local.agents.enumerated() {
            // A Project's coordinator is its conversation, never an ordinary thread row.
            guard source.local.isSidebarThread(agent, workers: workers) || agent.designID != nil else { continue }
            if let design = agent.designID, designs.contains(design) { continue }
            let automation = localRuns[agent.id]
            let notSignedIn = source.notSignedIn.contains(agent.id)
            // A subagent's question goes to its parent, never to the user: only the thread's own
            // question, or a missing sign-in, puts its row in Needs you.
            let needsYou = agent.status == .blocked || notSignedIn || (agent.startPhase == .cantStart && automation == nil)
            let run = automation.flatMap { source.openRuns[$0.id] }.flatMap { $0.agentID == agent.id ? $0 : nil }
            var row = localRow(agent, automation: automation, run: run, needsYou: needsYou,
                               failed: source.failedTurns.contains(agent.id), cannotStart: source.cannotStart.contains(agent.id),
                               stoppedUnexpectedly: source.stoppedUnexpectedly.contains(agent.id), notSignedIn: notSignedIn,
                               opening: source.openingTurns.contains(agent.id), since: source.statusSince[agent.id])
            if let pull = source.pullRequests[agent.id] { row.attach(pull) }
            row.group = agent.group
            row.threadSpace = .init(host: PageHost.localID, id: agent.spaceID, repoKey: localRepos[agent.spaceID])
            row.context = .init(space: localNames[agent.spaceID], engine: (agent.engine ?? .pi).rawValue,
                                icon: source.local.sidebarIcons?[agent.spaceID.rawValue])
            if let lead = agent.orchestrator { mark(&row, lead, agents: source.local.agents) }
            if let info = sentInfo(of: agent, source) { sent[row.id] = info }
            if let dispatch = agent.dispatchedFrom?.dispatchID { sentThreads.insert(dispatch) }
            // A manual automation's watcher run folds under it while live; a triggered run's thread is ordinary but
            // folds under its automation while that is on (as in the space tree). One waiting on you stays in Needs you;
            // a run of an automation that isn't active is a thread like any other.
            let origin = automation == nil ? agent.automationOrigin.flatMap { localAutomations[$0.automationID] } : nil
            // A watcher that can't start isn't running: it stays in Recents.
            let watching = automation != nil && row.automationLive && row.section != .recents
            var parent: Automation?
            if let automation {
                if watching || automation.activeTrigger { parent = automation }
                else if row.section == .automations { row.section = row.completion != nil ? .done : .recents }
            } else if let origin, origin.activeTrigger {
                parent = origin
            }
            if let parent {
                let starting = agent.status == .working || source.openingTurns.contains(agent.id)
                tally(&row, parent, host: PageHost.localID, hostIndex: 0, hostName: nil, agent: agent,
                      running: agent.status != .blocked && !agent.isStarting && (starting || watching),
                      watcher: watching, needsYou: needsYou)
            }
            appendEntry(row, automation == nil && parent == nil ? .local(agent.id) : nil, needsYou: needsYou,
                                 key: agent.lastActiveAt ?? -1, host: 0, index: index)
        }
        for automation in source.local.automations where automation.activeTrigger {
            let key = AutomationKey(host: PageHost.localID, automation: automation.id)
            if tallies[key] == nil { tallies[key] = AutomationTally(automation: automation, host: 0, hostName: nil) }
        }
        if source.designs {
            // A system build opens from its system. Remove from Recents hides a design's
            // sidebar row until it changes again (DesignRecentsMenu).
            for (index, design) in source.local.designs.enumerated() where design.inRecents {
                appendEntry(designRow(design), nil, needsYou: false, key: design.lastActiveAt, host: 0, index: index)
            }
        }
        for (hostIndex, host) in source.hosts.enumerated() {
            let watchers = Dictionary(host.state.automations.compactMap { automation in automation.agentID.map { ($0, automation) } },
                                      uniquingKeysWith: { first, _ in first })
            let automations = Dictionary(host.state.automations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let hostNames = names(host.state.spaces)
            let hostRepos = repos(host.state.spaces)
            let hostWorkers = host.state.projectWorkerIDs
            // A host sends no design's agent (`withoutDesigns`); one from before that is no thread either.
            for (index, agent) in host.state.agents.enumerated() where host.state.isSidebarThread(agent, workers: hostWorkers) {
                // Nothing on an offline host can be answered, so none of it waits on you here.
                let watcher = watchers[agent.id]
                let needsYou = !host.offline && (agent.status == .blocked || (agent.startPhase == .cantStart && watcher == nil))
                let origin = watcher == nil ? agent.automationOrigin.flatMap { automations[$0.automationID] } : nil
                // A host sends no run log with its state: its watcher is live by the run last read, else as the host
                // reads a run with none (`AutomationRun.isLive`). An offline host's automations are not shown; their runs
                // read as its other threads do.
                let live = watcher.map { watcher in
                    let run = source.hostRuns[AutomationKey(host: host.id, automation: watcher.id)].flatMap { $0.agentID == agent.id ? $0 : nil }
                    return AutomationRun.isLive(agentStatus: agent.status, run: run)
                } ?? false
                var parent: Automation?
                if !host.offline, let candidate = watcher ?? origin, live || candidate.activeTrigger { parent = candidate }
                var row = remoteRow(agent, host: host, automation: watcher != nil, needsYou: needsYou, folded: parent != nil,
                                    namesHost: source.namesHosts)
                row.group = agent.group
                row.threadSpace = .init(host: host.id, id: agent.spaceID, repoKey: hostRepos[agent.spaceID])
                row.context = .init(space: hostNames[agent.spaceID], engine: (agent.engine ?? .pi).rawValue,
                                    icon: host.state.sidebarIcons?[agent.spaceID.rawValue])
                if let lead = agent.orchestrator { mark(&row, lead, agents: host.offline ? [] : host.state.agents) }
                if let info = sentInfo(of: agent, host: host.id, source) { sent[row.id] = info }
                if let dispatch = agent.dispatchedFrom?.dispatchID { sentThreads.insert(dispatch) }
                if let parent {
                    tally(&row, parent, host: host.id, hostIndex: hostIndex + 1, hostName: host.name, agent: agent,
                          running: agent.status == .working && !agent.isStarting, watcher: live, needsYou: needsYou)
                }
                let pin = watcher == nil && parent == nil ? PinnedThread.remote(RemoteAgentRef(hostID: host.id, agentID: agent.id)) : nil
                appendEntry(row, pin, needsYou: needsYou, key: agent.lastActiveAt ?? -1, host: hostIndex + 1, index: index)
            }
            for automation in host.state.automations where !host.offline && automation.activeTrigger {
                let key = AutomationKey(host: host.id, automation: automation.id)
                if tallies[key] == nil { tallies[key] = AutomationTally(automation: automation, host: hostIndex + 1, hostName: host.name) }
            }
            // A host's design (while it serves designs) is a design row that opens its agent's
            // layout, the design's screen; one whose agent is gone there has the host start one.
            if source.designs {
                for (index, design) in host.state.designs.enumerated()
                where design.inRecents && !design.buildsSystem && !listedDesigns.contains(design.id) {
                    let agent = host.state.agents.first(where: { $0.id == design.agentID })
                        ?? host.state.agents.first(where: { $0.designID == design.id })
                    let id: SidebarRowID = agent.map { .remote(RemoteAgentRef(hostID: host.id, agentID: $0.id)) }
                        ?? .remoteDesign(RemoteDesignRef(hostID: host.id, designID: design.id))
                    var row = designRow(design)
                    row = SidebarListRow(id: id, title: row.title, leading: row.leading,
                                         accessory: source.namesHosts ? .tag(host.name) : row.accessory, section: .designs, help: row.help,
                                         accessibilityLabel: row.accessibilityLabel + (source.namesHosts ? ", on \(host.name)" : ""), worktree: false,
                                         automation: nil, automationLive: false)
                    row.offline = host.offline
                    appendEntry(row, nil, needsYou: false, key: design.lastActiveAt, host: hostIndex + 1, index: index)
                }
                listedDesigns.formUnion(host.state.designs.map(\.id))
            }
        }
        // Work this Mac sent that has no thread yet: a row of its own, nested under its sender or standing alone.
        for (offset, pending) in dispatchRows(source, threads: sentThreads).enumerated() {
            sent[pending.row.id] = pending.info
            appendEntry(pending.row, nil, needsYou: false, key: pending.key, host: 0, index: source.local.agents.count + offset)
        }
        // Most recently active first. Agents no host has timed (older hosts and state files)
        // follow, newest created first; ties keep This Mac first, then the hosts in order.
        let order = entryKeys.indices.sorted { a, b in
            let (x, y) = (entryKeys[a], entryKeys[b])
            if x.key != y.key { return x.key > y.key }
            if x.host != y.host { return x.host < y.host }
            return x.index > y.index
        }
        var lists = SidebarLists()
        var pinnedRows: [PinnedThread: SidebarListRow] = [:]
        var calm: [SidebarListRow] = []
        var groups: [SidebarThreadGroup] = []
        var pinnedGroups: Set<String> = []
        for entryIndex in order {
            let entry = entries[entryIndex]
            if !entry.needsYou, entry.row.id.dispatchID == nil { calm.append(entry.row) }
            // A grouped thread is listed under its group, wherever that is; one asking you is in Needs you too.
            if source.threadGroups, entry.row.pinnable, let group = entry.row.group {
                var member = entry.row
                member.groupMember = true
                // Done until it is opened, as in Done; then it reads as Recents' threads do.
                if member.section == .done, seen[member.id] == member.completion { member.section = .recents }
                // Groups mix states, so their heading can't say which thread is working.
                if member.accessory == .none && !member.offline {
                    switch member.section {
                    case .working: member.accessory = .text("Working")
                    case .done: member.accessory = .text("Done")
                    default: break
                    }
                }
                if let index = groups.firstIndex(where: { $0.id == group.id }) {
                    groups[index].rows.append(member)
                } else {
                    groups.append(SidebarThreadGroup(id: group.id, name: group.name, rows: [member]))
                }
                if entry.pin != nil { pinnedGroups.insert(group.id) }
                if entry.needsYou {
                    var row = entry.row
                    row.subtitle = row.subtitle ?? SHSidebarRow.Subtitle("In \(group.name)")
                    row.accessibilityLabel += ", in \(group.name)"
                    row.help += " · In \(group.name)"
                    lists.needsYou.append(row)
                }
                continue
            }
            if let pin = entry.pin {
                pinnedRows[pin] = entry.row
                continue
            }
            if entry.row.orchestrator, entry.row.section != .needsYou {
                lists.orchestrators.append(entry.row)
                continue
            }
            switch entry.row.section {
            case .needsYou: lists.needsYou.append(entry.row)
            case .working: lists.working.append(entry.row)
            case .done:
                if seen[entry.row.id] == entry.row.completion { lists.recents.append(entry.row) }
                else { lists.done.append(entry.row) }
            case .designs: lists.designs.append(entry.row)
            case .automations: lists.automations.append(entry.row)
            // A thread row is never a Project; Projects are listed from `state.projects`.
            case .recents, .pinned, .projects, .orchestrators, .groups: lists.recents.append(entry.row)
            }
        }
        lists.pinned = pins.threads.compactMap { pinnedRows[$0] }
        for var group in groups {
            // Asking you first, then as derived: most recently active first.
            group.rows = group.rows.filter { $0.section == .needsYou } + group.rows.filter { $0.section != .needsYou }
            // Only what tells its threads apart: their space, when they are in more than one (a host's thread already ends with its Mac).
            if Set(group.rows.map { $0.context?.space }).count > 1 {
                for index in group.rows.indices where group.rows[index].subtitle == nil {
                    group.rows[index].subtitle = group.rows[index].context?.space.map { SHSidebarRow.Subtitle($0) }
                }
            }
            if pinnedGroups.contains(group.id) { lists.pinnedGroups.append(group) } else { lists.groups.append(group) }
        }
        // A run asking you first, then running, then the rest by their latest run, then by name.
        // A Goal loop whose cycle waits on your Pick ranks with a run asking you, and one whose cycle goes with a running one.
        func rank(_ key: AutomationKey, _ tally: AutomationTally) -> Int {
            guard tally.automation.loop != nil, let phase = source.loopCycles[key]?.phase else { return tally.rank }
            return phase == .picking ? 0 : phase.isEnded ? tally.rank : min(tally.rank, 1)
        }
        let ordered = tallies.sorted { a, b in
            let (ra, rb) = (rank(a.key, a.value), rank(b.key, b.value))
            if ra != rb { return ra < rb }
            if a.value.latest != b.value.latest { return a.value.latest > b.value.latest }
            let order = a.value.automation.name.localizedStandardCompare(b.value.automation.name)
            if order != .orderedSame { return order == .orderedAscending }
            return a.value.host != b.value.host ? a.value.host < b.value.host : a.key.automation.rawValue < b.key.automation.rawValue
        }
        // Rows from more than one host name theirs, so same-named automations on two hosts tell apart, where the
        // sidebar names hosts at all (not on the phone and iPad).
        let manyHosts = source.namesHosts && Set(tallies.values.map(\.host)).count > 1
        lists.automationRows = ordered.map { key, tally in
            automationRow(key, tally, status: source.triggerStatuses[key],
                          allPaused: key.host == PageHost.localID && source.triggersAllPaused, unread: source.unreadRunCounts[key] ?? 0,
                          showHost: manyHosts, cycle: tally.automation.loop == nil ? nil : source.loopCycles[key])
        }
        // Each automation's runs sit together under it, most recently active first.
        let position = Dictionary(uniqueKeysWithValues: lists.automationRows.enumerated().map { ($1.key, $0) })
        lists.automations = lists.automations.indices.sorted { a, b in
            let ka = lists.automations[a].foldedUnder.flatMap { position[$0] } ?? .max, kb = lists.automations[b].foldedUnder.flatMap { position[$0] } ?? .max
            return ka != kb ? ka < kb : a < b
        }.map { lists.automations[$0] }
        // A Goal loop's step thread under its loop drops the loop's name its title repeats: "Build · Cycle 4".
        lists.automations = lists.automations.map { row in
            guard let key = row.foldedUnder, let loop = tallies[key]?.automation, loop.loop != nil,
                  row.title.hasPrefix(loop.name + " · ") else { return row }
            var row = row
            row.title = String(row.title.dropFirst(loop.name.count + 3))
            return row
        }
        lists.done = lists.done.indices.sorted { a, b in
            let left = source.completions[lists.done[a].id], right = source.completions[lists.done[b].id]
            let leftTime = left?.completedAt ?? -1, rightTime = right?.completedAt ?? -1
            return leftTime != rightTime ? leftTime > rightTime : (left?.generation ?? 0) > (right?.generation ?? 0)
        }.map { lists.done[$0] }
        lists.activity = order.compactMap { index in entries[index].needsYou ? entries[index].row : nil } + calm
        // Next and Review Next read each thread by its own state, before a sent thread is drawn under its starter's group.
        lists.supervisionQueues = supervisionQueues(source, lists: lists, seen: seen)
        // A sent thread under the thread that sent it, in whichever group that is (FleetSubthreads). `activity` and the digits read the rows
        // as derived, so they never see a thread twice.
        var grouped = [lists.needsYou, lists.working, lists.done, lists.pinned, lists.recents, lists.orchestrators]
        SidebarSent.arrange(&grouped, by: sent)
        (lists.needsYou, lists.working, lists.done, lists.pinned, lists.recents, lists.orchestrators) = (grouped[0], grouped[1], grouped[2], grouped[3], grouped[4], grouped[5])
        return lists
    }

    private static func supervisionQueues(_ source: SidebarSource, lists: SidebarLists,
                                          seen: [SidebarRowID: Int]) -> SupervisionQueues<SidebarRowID> {
        let pinnedGrouped = lists.pinnedGroups.flatMap(\.rows), grouped = lists.groups.flatMap(\.rows)
        let blocked = lists.needsYou + (lists.pinned + pinnedGrouped).filter { $0.section == .needsYou }
        let done = lists.done + (lists.pinned + pinnedGrouped + grouped).filter { $0.section == .done && seen[$0.id] != $0.completion }
        guard !blocked.isEmpty || !done.isEmpty else { return SupervisionQueues(blocked: [], unseenDone: []) }
        var agents: [SidebarRowID: Agent] = [:]
        for agent in source.local.agents { agents[.local(agent.id)] = agent }
        for host in source.hosts where !host.offline {
            for agent in host.state.agents { agents[.remote(.init(hostID: host.id, agentID: agent.id))] = agent }
        }
        return SupervisionQueues(blocked: blocked.compactMap { row in
            guard !row.offline, let agent = agents[row.id] else { return nil }
            let since: Double? = if case .local(let id) = row.id {
                source.statusSince[id].map { $0.timeIntervalSince1970 * 1000 }
            } else { nil }
            return .init(row.id, since: since ?? agent.lastActiveAt)
        }, unseenDone: done.compactMap { row in
            guard !row.offline, let agent = agents[row.id] else { return nil }
            return .init(row.id, since: agent.completedAt ?? agent.lastActiveAt, changedFiles: agent.checkout?.changedFiles ?? 0)
        })
    }

    /// The row of the thread that sent `agent` to another Mac (`Agent.dispatchedFrom`): This Mac's, or a connected host's. Nil for a
    /// thread the person started, or whose sender is on a Mac this one isn't connected to.
    public static func fleetSender(of agent: Agent, _ source: SidebarSource) -> SidebarRowID? {
        guard let from = agent.dispatchedFrom, let sender = from.agentID else { return nil }
        if let local = source.localFleetID, from.hostID == local { return .local(sender) }
        return source.hosts.first { $0.fleetID == from.hostID }.map { .remote(RemoteAgentRef(hostID: $0.id, agentID: sender)) }
    }

    /// The short reason a Needs you row gives: the agent's own word or two for its question
    /// ("retention?"), else the question cut short; else "ASK".
    public static func reason(question: String?, short: String? = nil) -> String {
        if let question = question.flatMap(nonEmpty) { return shortened(short.flatMap(nonEmpty) ?? question) }
        return "ASK"
    }

    /// One line, at most `SHSidebarMetrics.reasonLength` characters (`NeedsYouReason`).
    public static func shortened(_ text: String) -> String {
        NeedsYouReason.shortened(text, limit: SHSidebarMetrics.reasonLength)
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func localRow(_ agent: Agent, automation: Automation?, run: AutomationRun?,
                         needsYou: Bool, failed: Bool, cannotStart: Bool = false, stoppedUnexpectedly: Bool = false,
                         notSignedIn: Bool = false,
                         opening: Bool = false, since: Date?) -> SidebarListRow {
        var agent = agent
        let starting = agent.isStarting && automation == nil
        // Why is in its thread, with the fix and Retry. An automation's own watcher keeps its place among the automations.
        let blockedStart = agent.startPhase == .cantStart && automation == nil
        let needsYou = needsYou || blockedStart
        let cannotStart = cannotStart && !blockedStart
        if opening, agent.status == .idle { agent.status = .working }
        // Failed qualifies a finished agent, or one restored idle with its failure remembered.
        let failed = failed && (agent.status == .done || agent.status == .idle)
        let live = automation != nil && AutomationRow.isLive(agent, run: run)
        let leading: SHSidebarRow.Leading
        let accessory: SHSidebarRow.Accessory
        let word: String
        if notSignedIn, !starting {
            // PiAuthStates' `.notSignedIn`: it waits for a sign-in, in Needs you.
            leading = automation == nil ? .dot(.attention) : .glyph("bolt", attention: true)
            accessory = .reason("sign in")
            word = "not signed in"
        } else if blockedStart {
            leading = .dot(.attention)
            accessory = .reason("can't start")
            word = "can't start"
        } else if starting {
            leading = .dot(.queued)
            accessory = .text("starting")
            word = "starting"
        } else if needsYou {
            leading = automation == nil ? .dot(.attention) : .glyph("bolt", attention: true)
            accessory = .reason(reason(question: agent.waitingOn, short: agent.waitingReason))
            word = "needs you"
        } else if cannotStart {
            leading = automation == nil ? .dot(.failed) : .glyph("bolt", attention: false)
            word = stoppedUnexpectedly ? "stopped" : "can't start"
            accessory = .text(word, tone: .failed)
        } else if automation != nil {
            leading = .glyph("bolt", attention: false)
            if live {
                accessory = since.map { .elapsed(since: $0) } ?? .text("running")
                word = "running"
            } else {
                accessory = failed ? .text("failed", tone: .failed) : .text("done")
                word = failed ? "failed" : "done"
            }
        } else {
            leading = .dot(failed ? .failed : AgentState(agent.status))
            // No dot says it failed any more: the word does.
            accessory = agent.status == .working ? since.map { .elapsed(since: $0) } ?? .none
                : failed ? .text("failed", tone: .failed) : .none
            word = AgentRow.statusWord(agent.status, turnFailed: failed)
        }
        // A completion the host says was opened, here or on another device, is no longer Done.
        let finished = !needsYou && !cannotStart && agent.completionSeen != true
            && (agent.status == .done || failed || (automation != nil && !live && run?.settledAt != nil))
        let section: SidebarActivitySection = needsYou ? .needsYou : starting ? .working : cannotStart ? .recents
            : automation != nil ? .automations : live || agent.status == .working ? .working : finished ? .done : .recents
        return SidebarListRow(
            id: .local(agent.id), title: agent.name, leading: leading,
            accessory: accessory, hasGoal: agent.goalState != nil,
            section: section, completion: finished ? 1 : nil,
            help: agent.worktreeBranch.map { "\(agent.name) · worktree \($0)" } ?? agent.name,
            accessibilityLabel: label(agent, word: word, automation: automation != nil, host: nil)
                + (agent.goalState != nil ? ", goal" : ""),
            worktree: agent.worktreeBranch != nil, automation: automation?.id, automationLive: live, isStarting: starting)
    }

    /// An active automation's row: its bolt, name and one word, from what its runs add up to and its trigger's status.
    /// `cycle`: a Goal loop's newest cycle, whose step its word names while it goes ("pick", "building").
    public static func automationRow(_ key: AutomationKey, _ tally: AutomationTally, status: AutomationTriggerStatus?,
                              allPaused: Bool, unread: Int, showHost: Bool = false, cycle: LoopCycle? = nil) -> SidebarAutomation {
        let automation = tally.automation
        var (word, tone) = automationWord(automation, running: tally.running, asking: tally.asking, status: status, allPaused: allPaused)
        if !tally.asking, let step = LoopWords.sidebarWord(cycle) {
            (word, tone) = (step, cycle?.phase == .picking ? .attention : nil)
        }
        let paused = automation.isTriggered && (allPaused || status?.allPaused == true || status?.state == .paused)
        let reason = paused || status?.state == .retrying ? status?.reason : nil
        let place = tally.hostName.map { " on \($0)" } ?? ""
        var label = ["\(automation.name)\(place)", "loop", word]
        if unread > 0 { label.append("\(unread) unread") }
        if tally.runs > 0 { label.append(tally.runs == 1 ? "1 run" : "\(tally.runs) runs") }
        var row = SidebarAutomation(
            key: key, name: showHost ? [automation.name, tally.hostName].compactMap { $0 }.joined(separator: " · ") : automation.name, word: word, tone: tone,
            attention: tally.asking || cycle?.phase == .picking, unread: unread,
            triggered: automation.isTriggered, paused: paused, live: tally.live && !automation.isTriggered,
            project: automation.projectID != nil, runs: tally.runs,
            help: ["\(automation.name)\(place)", reason].compactMap { $0 }.joined(separator: ": "),
            accessibilityLabel: label.joined(separator: ", "))
        row.waitsOnPick = cycle?.phase == .picking
        return row
    }

    /// The word an active automation's row ends with, in the mono of a design's board count: a run asking you, then how
    /// many run, then a paused or retrying trigger (`failed` when an error paused it), then when a schedule runs next
    /// ("next 09:00", on the host's clock) or "watching" for GitHub.
    public static func automationWord(_ automation: Automation, running: Int, asking: Bool, status: AutomationTriggerStatus?,
                               allPaused: Bool) -> (word: String, tone: AgentState?) {
        if asking { return ("asked you", .attention) }
        guard automation.isTriggered else { return ("running", .running) }
        if running > 0 { return ("\(running) running", .running) }
        if allPaused || status?.allPaused == true || status?.state == .paused { return ("paused", status?.reason == nil ? nil : .failed) }
        if status?.state == .retrying { return ("retrying", nil) }
        guard case .schedule = automation.trigger else { return ("watching", nil) }
        guard let next = status?.nextRunAt else { return ("scheduled", nil) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = status?.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: next))
        return (String(format: "next %02d:%02d", parts.hour ?? 0, parts.minute ?? 0), nil)
    }

    /// A design in its own sidebar group: the nib and its board count.
    private static func designRow(_ design: Design) -> SidebarListRow {
        let boards = RemoteDesignPresentation.boardsText(design.boardCount ?? 0)
        return SidebarListRow(
            id: .design(design.id), title: design.name, leading: .glyph("pencil.tip", attention: false),
            accessory: .text(boards), section: .designs, help: design.name, accessibilityLabel: "\(design.name), design, \(boards)",
            worktree: false, automation: nil, automationLive: false)
    }

    /// `folded`: it sits under its automation in Automations (else `automation` says). `namesHost`: the row ends with its Mac's name; without
    /// it (one Mac to name), with how long it has worked, as This Mac's rows do.
    public static func remoteRow(_ agent: Agent, host: SidebarSource.Host, automation: Bool,
                          needsYou: Bool, folded: Bool? = nil, namesHost: Bool = true) -> SidebarListRow {
        let leading: SHSidebarRow.Leading
        let accessory: SHSidebarRow.Accessory
        let word: String
        let starting = agent.isStarting && !automation && !host.offline
        let blockedStart = agent.startPhase == .cantStart && !automation && !host.offline
        let needsYou = needsYou || blockedStart
        if blockedStart {
            leading = .dot(.attention)
            accessory = .reason("can't start")
            word = "can't start"
        } else if starting {
            leading = .dot(.queued)
            accessory = .text("starting")
            word = "starting"
        } else if needsYou {
            leading = automation ? .glyph("bolt", attention: true) : .dot(.attention)
            accessory = .reason(reason(question: agent.waitingOn, short: agent.waitingReason))
            word = "needs you"
        } else if agent.harnessStopped == true, agent.status == .idle {
            // As This Mac's stopped rows read.
            leading = automation ? .glyph("bolt", attention: false) : .dot(.failed)
            word = "stopped"
            accessory = .text(word, tone: .failed)
        } else {
            leading = automation ? .glyph("bolt", attention: false) : .dot(AgentState(agent.status))
            // A Mac of the fleet is tagged as the boards draw it: "mini", not "Mac mini".
            if namesHost {
                accessory = .tag(host.fleetID == nil ? host.name : FleetWherePicker.tagName(host.name))
            } else if agent.status == .working, let active = agent.lastActiveAt {
                accessory = .elapsed(since: Date(timeIntervalSince1970: active / 1000))
            } else {
                accessory = .none
            }
            word = AgentRow.statusWord(agent.status)
        }
        let help = agent.worktreeBranch.map { "\(agent.name) · worktree \($0)" } ?? agent.name
        return SidebarListRow(
            id: .remote(RemoteAgentRef(hostID: host.id, agentID: agent.id)), title: agent.name, leading: leading,
            accessory: accessory, hasGoal: agent.goalState != nil,
            section: needsYou ? .needsYou : starting && folded != true ? .working : folded ?? automation ? .automations : host.offline ? .recents : agent.status == .working ? .working
                : agent.status == .done && agent.completionSeen != true ? .done : .recents,
            completion: agent.status == .done && agent.completionSeen != true ? 1 : nil,
            offline: host.offline, help: host.offline ? "\(help) · \(host.name) is offline" : help,
            accessibilityLabel: label(agent, word: word, automation: automation, host: namesHost ? host.name : nil)
                + (host.offline ? ", host offline" : "") + (agent.goalState != nil ? ", goal" : ""),
            worktree: agent.worktreeBranch != nil, automation: nil, automationLive: false, isStarting: starting)
    }

    private static func label(_ agent: Agent, word: String, automation: Bool, host: String?) -> String {
        var parts = [agent.name]
        if automation { parts.append("loop") }
        if agent.worktreeBranch != nil { parts.append("worktree") }
        parts.append(word)
        if let host { parts.append("on \(host)") }
        return parts.joined(separator: ", ")
    }

    // MARK: Destinations

    /// One destination row, in the order they draw.
    public struct Destination: Equatable, Identifiable {
        public enum Target: Hashable {
            case page(MainDestination)
        }

        public let target: Target
        public let title: String
        public let icon: SHSidebarDestination.Icon
        public let selected: Bool
        public let child: Bool
        public let trailing: SHSidebarDestination.Trailing

        public var id: Target { target }

        public init(target: Target, title: String, icon: SHSidebarDestination.Icon, selected: Bool, child: Bool,
                    trailing: SHSidebarDestination.Trailing) {
            self.target = target
            self.title = title
            self.icon = icon
            self.selected = selected
            self.child = child
            self.trailing = trailing
        }
    }

    /// New thread (with its chord), Designs while the Design tool is on (selected on its page and on New design), Loops,
    /// Issues & PRs (with its Needs you count) and Usage,
    /// as every ProjectLead board draws them. Fleet, Design systems and Extensions have no sidebar row: the command palette
    /// opens them ("Open Fleet", "Open Design systems", "Open Extensions"), Settings ▸ Fleet and Settings ▸ Pi hold the
    /// same settings, and a notification still opens Fleet. Archive is not built, so it is not shown. The Mac and the touch sidebars
    /// (iPhone, iPhone Duo, iPad) both draw these rows: Designs, Projects and Loops are the sections under them.
    public static func destinations(shown: MainDestination?, newThreadChord: String, designs: Bool = false,
                             automations: SHSidebarDestination.Trailing = .none, forge: Int = 0) -> [Destination] {
        var rows = [
            Destination(target: .page(.newThread), title: "New thread", icon: .symbol("square.and.pencil"), selected: shown == .newThread,
                        child: false, trailing: newThreadChord.isEmpty ? .none : .keycaps(newThreadChord)),
        ]
        if designs {
            rows.append(Destination(target: .page(.designs), title: "Designs", icon: .symbol("pencil.tip"),
                                    selected: shown == .designs || shown == .newDesign, child: false, trailing: .none))
        }
        rows.append(Destination(target: .page(.automations), title: "Loops", icon: .symbol(SHGlyph.loops.symbolName),
                                selected: shown == .automations, child: false, trailing: automations))
        // PRSidebarPinned: what needs you across the repositories this host knows.
        rows.append(Destination(target: .page(.forge), title: "Issues & PRs", icon: .symbol(ForgeSymbol.pullRequest),
                                selected: shown == .forge, child: false, trailing: forge > 0 ? .count(forge) : .none))
        // UsageA2: what every Mac's threads spent.
        rows.append(Destination(target: .page(.usage), title: "Usage", icon: .symbol(SHGlyph.usage.symbolName),
                                selected: shown == .usage, child: false, trailing: .none))
        return rows
    }

    /// The Automations row's trailing: a trigger stopped by an error ("1 paused"), else runs
    /// nobody opened, else "paused" while Pause all triggers holds them all.
    public static func automationsTrailing(runs: [AutomationID: [AutomationRun]], statuses: [AutomationID: AutomationTriggerStatus],
                                    allPaused: Bool) -> SHSidebarDestination.Trailing {
        automationsTrailing(unread: runs.values.reduce(0) { $0 + $1.filter(\.unread).count }, statuses: statuses.values, allPaused: allPaused)
    }

    /// The same, from runs already counted: the touch sidebars read every paired Mac's automations at once.
    public static func automationsTrailing(unread: Int, statuses: some Sequence<AutomationTriggerStatus>, allPaused: Bool) -> SHSidebarDestination.Trailing {
        let failing = statuses.filter { $0.state == .paused && $0.reason != nil && !$0.allPaused }.count
        if failing > 0, !allPaused { return .alert("\(failing) paused") }
        if unread > 0 { return .count(unread) }
        return allPaused ? .alert("paused") : .none
    }

    /// What VoiceOver reads for a destination: its title and what its trailing says.
    public static func accessibilityLabel(_ row: Destination) -> String {
        switch row.trailing {
        case .count(let count): "\(row.title), \(count)\(row.target == .page(.forge) ? " need you" : " unread")"
        case .alert(let text), .attention(let text): "\(row.title), \(text)"
        case .none, .keycaps: row.title
        }
    }

    // MARK: Footer

    /// The footer's second line: "This Mac · demo-mac".
    public static func footerDetail(computerName: String?) -> String {
        let name = computerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "This Mac" : "This Mac · \(name)"
    }

#if os(macOS)
    /// The Mac's user and computer, read once.
    @MainActor public static let footer: (name: String, detail: String) = {
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?
        return (NSFullUserName(), footerDetail(computerName: computer))
    }()
#endif
}
