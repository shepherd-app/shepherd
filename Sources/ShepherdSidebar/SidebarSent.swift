import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// A thread another thread started, here (`agent_spawn`) or on any Mac, is a thread like any other (FleetSubthreads): the same dot, second line and menu as
// one that is here, tagged with the Mac that has it. The one relationship a row shows is that it nests under the thread that started it, working or finished. Work that has no
// thread yet is a row in a starting state ("starting on mini") that becomes the real thread when it starts. Plain values derived with the lists,
// never in a view's body.

/// Who started a thread: what the tree needs to nest its row.
public struct SidebarSentInfo: Equatable {
    /// The row of the thread that started it, when this Mac can name it.
    public var sender: SidebarRowID?
    /// When it was started, in epoch milliseconds: a thread lists the ones it started in this order.
    public var at: Double
    /// The second line of a thread another Mac was sent, in the boards' words: "mini, delivering", "mini, done".
    public var line: String? = nil
    /// The line in place of `line` when the thread isn't under the thread that sent it and is back: "mini, sent by Speed up checkout CI".
    public var alone: String? = nil
    public var tone: FleetSentStage.Mark? = nil
    /// `line` says more than the thread's own state, which is all a row's label has: work "awaiting review" is on a thread that is done.
    var spoken = false
    var ownLine = false
    var settled = false
    /// The lead explicitly cleared this thread's history and nothing fresh arrived since: `arrange` hides it from
    /// visible rows unless it has a visible descendant; navigation, history and search keep it.
    var clearedQuiet = false
    /// The work's tone, in place of `tone`'s.
    var workTone: SHSidebarRow.Subtitle.Tone?
    /// When it was stopped says nothing about it, so the row has no time.
    var untimed = false
    /// Why, for help and VoiceOver: a row has no room for it.
    var reason = ""
    var hostName: String?
    var status: String?
}

extension AgentState {
    public init(_ mark: FleetSentStage.Mark) {
        switch mark {
        case .hollow: self = .idle
        case .running: self = .running
        case .failed: self = .failed
        case .done: self = .done
        }
    }
}

extension SHSidebarRow.Subtitle.Tone {
    public init(_ mark: FleetSentStage.Mark?) {
        switch mark {
        case .running?: self = .running
        case .failed?: self = .failed
        case .hollow?, .done?, nil: self = .quiet
        }
    }
}

private extension OrchestratorReviewStage {
    var title: String {
        switch self {
        case .awaitingReview: "Awaiting review"
        case .reviewing: "Reviewing"
        case .changesRequested: "Changes requested"
        case .verifying: "Verifying"
        case .waitingOnWork: "Waiting on work"
        case .readyToMerge: "Ready to merge"
        case .merged: "Merged"
        case .noPullRequest: "No PR"
        case .closed: "PR closed"
        case .failed: "Failed"
        case .checksFailed: "Checks failed"
        }
    }

    var tone: SHSidebarRow.Subtitle.Tone {
        switch self {
        case .reviewing, .verifying: .running
        case .failed, .checksFailed: .failed
        default: .quiet
        }
    }

    /// A verification hold names its actual dependency and state. A hold on settled, failed or
    /// cleared work wants the lead's attention; an open one only waits.
    func waitingLine(target: Int, dependency: OrchestratorWork?) -> (text: String, tone: SHSidebarRow.Subtitle.Tone) {
        switch dependency?.state {
        case nil:
            return ("Waiting on W\(target) · cleared", .attention)
        case .merged:
            return ("Waiting on W\(target) · merged", .attention)
        case .done:
            return ("Waiting on W\(target) · done", .attention)
        case .failed:
            return ("Waiting on W\(target) · failed", .attention)
        case .needsYou:
            return ("Waiting on W\(target) · needs you", .attention)
        case .stopped:
            return ("Waiting on W\(target) · stopped", .attention)
        case .waiting, .working, .inReview:
            return ("Waiting on W\(target)", .quiet)
        }
    }
}

extension SidebarDerivation {
    /// The tree facts of a thread another Mac or thread started; nil for any other. `host` is the connected host it runs on, nil for This Mac.
    public static func sentInfo(of agent: Agent, host: UUID? = nil, _ source: SidebarSource) -> SidebarSentInfo? {
        if let started = agent.startedBy {
            var info = SidebarSentInfo(sender: startedByRow(started.agentID, near: host, source), at: started.at)
            // A move keeps startedBy, but the ledger stays with the resolved sender.
            if let sender = senderLead(info.sender, child: agent.id, host: host, source) {
                let lead = sender.lead
                if let work = lead.work(of: agent.id) {
                    // A receipt lets the row fold while the host finishes retirement.
                    // A newer turn, dependency or failed preflight keeps it in the active branch.
                    let eligible: Bool
                    if let assignment = started.orchestratorWork {
                        eligible = assignment == work.id && lead.retirableThreads.contains(agent.id)
                            && (agent.completedAt ?? .infinity) <= (work.reportedAt?.timeIntervalSince1970 ?? 0) * 1000
                    } else {
                        eligible = lead.finishedThreads.contains(agent.id)
                    }
                    info.settled = eligible && work.retirementIssue == nil && !work.state.isOpen
                        && (agent.status == .idle || agent.status == .done)
                        && agent.waitingOn == nil && agent.waitingReason == nil && agent.keptQuestion == nil
                        && agent.goalWaitingOn == nil && agent.lastFailure == nil && agent.harnessStopped != true
                        && (host != nil || (!source.failedTurns.contains(agent.id) && !source.cannotStart.contains(agent.id)
                            && !source.openingTurns.contains(agent.id)))
                    // An Orchestrator's work says how far it is, not only whether its thread runs.
                    let stage = lead.reviewStage(for: work.id, agents: sender.agents)
                    let badge = host == nil ? source.pullRequests[agent.id]?.badge.text : nil
                    // Dispatched, and its turn hasn't begun: without a word it reads as idle.
                    let starting = work.state == .working && agent.status == .idle
                    if let issue = work.retirementIssue {
                        info.line = issue
                        info.workTone = .attention
                        info.spoken = true
                    } else if let words = starting ? ("Starting", .quiet)
                        : outcome(work, stage: stage, badge: badge, dependency: work.reviewMark?.waitingOn.flatMap { lead[$0] }) {
                        info.line = words.text
                        info.workTone = words.tone
                        info.spoken = true
                        info.ownLine = stage != nil
                        info.untimed = starting || stage != nil || work.state == .stopped
                        info.reason = [.needsYou, .failed].contains(work.state) ? work.detail : ""
                    }
                } else if lead.clearedThreads.contains(agent.id) {
                    // Explicitly cleared history, and nothing fresh since: a missing record alone proves nothing, so
                    // only the lead's own mark hides the row. A completed turn, seen and asking nothing, keeps it
                    // hidden; unread stays visible through the row's own section, and `arrange` keeps ancestors of
                    // anything visible.
                    info.clearedQuiet = (agent.status == .idle || agent.status == .done)
                        && agent.completedAt != nil
                        && agent.waitingOn == nil && agent.waitingReason == nil && agent.keptQuestion == nil
                        && agent.goalWaitingOn == nil && agent.lastFailure == nil && agent.harnessStopped != true
                        && (host != nil || (!source.failedTurns.contains(agent.id) && !source.cannotStart.contains(agent.id)
                            && !source.openingTurns.contains(agent.id)))
                }
            }
            return info
        }
        guard let from = agent.dispatchedFrom else { return nil }
        var info = SidebarSentInfo(sender: fleetSender(of: agent, source), at: from.at)
        if let record = source.fleet.record(from.dispatchID) {
            let stage = FleetSentStage.of(record, viewer: source.localFleetID, macs: source.fleet.macs)
            info.line = [stage.tag, record.state == .delivering ? "delivering" : stage.words].compactMap { $0 }.joined(separator: ", ")
            if stage.phase == .back {
                info.alone = [stage.tag, "sent by \(from.agentTitle.isEmpty ? "a thread" : from.agentTitle)"].compactMap { $0 }.joined(separator: ", ")
            }
            info.tone = stage.tone
            info.hostName = host.flatMap { id in source.hosts.first { $0.id == id }?.name }
                ?? record.targetHostName ?? record.targetHostID.flatMap { source.fleet.macs[$0] }
            info.status = record.state == .delivering ? "delivering" : record.state == .running ? "running" : stage.words
            // A thread that asks you says whose it is, as the boards' Needs you rows do.
            if agent.status == .blocked { info.line = "From \(from.agentTitle.isEmpty ? "a thread" : from.agentTitle)"; info.tone = nil }
        }
        return info
    }

    /// What an Orchestrator's work has come to, in the few words a row has room for; nil while its thread's own state says it all.
    static func outcome(_ work: OrchestratorWork, stage: OrchestratorReviewStage?, badge: String? = nil, dependency: OrchestratorWork? = nil)
        -> (text: String, tone: SHSidebarRow.Subtitle.Tone)? {
        if stage == .waitingOnWork, let target = work.reviewMark?.waitingOn {
            // A local badge already supplies the number in the row, help and VoiceOver.
            let number = work.pullRequest.map { "#\($0.number)" }
            let suffix = number == badge ? "" : number.map { " · " + $0 } ?? ""
            let line = OrchestratorReviewStage.waitingOnWork.waitingLine(target: target, dependency: dependency)
            return (line.text + suffix, line.tone)
        }
        if let stage {
            // A local badge already supplies the number in the row, help and VoiceOver.
            let number = work.pullRequest.map { "#\($0.number)" }
            let suffix = stage == .failed || number == badge ? "" : number.map { " · " + $0 } ?? ""
            return (stage.title + suffix, stage.tone)
        }
        switch work.state {
        case .needsYou: return ("Needs you", .attention)
        case .stopped: return ("Stopped", .quiet)
        case .done: return ("Done", .quiet)
        case .waiting, .working, .inReview, .merged, .failed: return nil
        }
    }

    static func mark(_ row: inout SidebarListRow, _ lead: OrchestratorLead, agents: [Agent]) {
        row.orchestrator = true
        let parts = summary(lead, agents: agents)
        guard row.subtitle == nil, let first = parts.first else { return }
        // A narrow row fits one: what matters most. The rest is in its help and for VoiceOver.
        row.subtitle = .init(first, ownLine: lead.work.contains { $0.state == .inReview || $0.state == .merged })
        let all = parts.joined(separator: ", ")
        row.accessibilityLabel += ", " + all
        row.help += " · " + all
    }

    /// The most pressing result survives a collapsed lead, even while unrelated work runs.
    static func summary(_ lead: OrchestratorLead, agents: [Agent]) -> [String] {
        func part(_ state: OrchestratorWork.State, _ word: String) -> String? {
            let count = lead.work.count { $0.state == state }
            return count > 0 ? "\(count) \(word)" : nil
        }
        func count(_ word: String, where matches: (OrchestratorWork) -> Bool) -> String? {
            let count = lead.work.count(where: matches)
            return count > 0 ? "\(count) \(word)" : nil
        }
        let personal = [part(.needsYou, "needs you")].compactMap { $0 }
        if lead.stopped { return ["Stopped"] + personal }
        let stages = lead.work.compactMap { lead.reviewStage(for: $0.id, agents: agents) }
        let counts = Dictionary(grouping: stages.filter { $0 != .waitingOnWork }, by: { $0 }).mapValues(\.count)
        let order: [OrchestratorReviewStage] = [.failed, .checksFailed, .changesRequested, .closed, .noPullRequest,
                                               .awaitingReview, .readyToMerge, .reviewing, .verifying]
        var parts = personal
        for stage in order {
            guard let count = counts[stage] else { continue }
            let word = stage == .noPullRequest ? "no PR" : stage == .closed ? "PR closed" : stage.title.lowercased()
            parts.append("\(count) \(word)")
        }
        // A verification hold is not running work: it names its actual dependency, never the verifying count.
        let waiters = lead.work.compactMap { item -> Int? in
            guard lead.reviewStage(for: item.id, agents: agents) == .waitingOnWork else { return nil }
            return item.reviewMark?.waitingOn
        }
        for target in Set(waiters).sorted() {
            let count = waiters.filter { $0 == target }.count
            parts.append("\(count) waiting on W\(target)")
        }
        // A claimed thread is underway, not queued: pending launches read as working.
        parts += [count("working") { $0.state == .working || $0.isPending },
                  count("waiting") { $0.state == .waiting && !$0.isPending },
                  part(.merged, "merged")].compactMap { $0 }
        return parts
    }

    private static func senderLead(_ sender: SidebarRowID?, child: AgentID, host: UUID?,
                                   _ source: SidebarSource) -> (lead: OrchestratorLead, agents: [Agent])? {
        let threads: [Agent]
        let id: AgentID
        let owner: UUID?
        switch sender {
        case .local(let local):
            (threads, id, owner) = (source.local.agents, local, nil)
        case .remote(let ref):
            guard let remote = source.hosts.first(where: { $0.id == ref.hostID }) else { return nil }
            (threads, id, owner) = (remote.state.agents, ref.agentID, ref.hostID)
        default: return nil
        }
        guard let lead = threads.first(where: { $0.id == id })?.orchestrator else { return nil }
        if owner != host {
            // StartedBy has no host ID. Don't borrow another Mac's outcome when the
            // sender is ambiguous or it still has its own copy of this child.
            func conflicts(_ agents: [Agent], on mac: UUID?) -> Bool {
                agents.contains { ($0.id == id && mac != owner) || ($0.id == child && mac != host) }
            }
            guard !conflicts(source.local.agents, on: nil),
                  !source.hosts.contains(where: { conflicts($0.state.agents, on: $0.id) }) else { return nil }
        }
        // The sender's snapshot decides "Reviewing"; an offline host's is last known, not live.
        if let owner, source.hosts.first(where: { $0.id == owner })?.offline == true { return (lead, []) }
        return (lead, threads)
    }

    /// The row of the thread that started one with `agent_spawn`: on the same host, else wherever it is now (either may have moved to another
    /// Mac since; a thread keeps its id when it moves). Nil when no host this Mac sees has it.
    public static func startedByRow(_ id: AgentID, near host: UUID?, _ source: SidebarSource) -> SidebarRowID? {
        if let host, source.hosts.first(where: { $0.id == host })?.state.agents.contains(where: { $0.id == id }) == true {
            return .remote(RemoteAgentRef(hostID: host, agentID: id))
        }
        if source.local.agents.contains(where: { $0.id == id }) { return .local(id) }
        return source.hosts.first { $0.state.agents.contains { $0.id == id } }.map { .remote(RemoteAgentRef(hostID: $0.id, agentID: id)) }
    }

    /// The threads this Mac started on other Macs that don't exist yet, and the ones that failed before they did: their own rows, with their facts. A
    /// thread that exists among `threads` is drawn as itself. One that is starting reads as a normal thread's row in Working; one that failed is a finished
    /// thread in Done with its reason in red.
    public static func dispatchRows(_ source: SidebarSource, threads: Set<UUID>, now: Date = Date()) -> [(row: SidebarListRow, info: SidebarSentInfo, key: Double, space: SpaceID?)] {
        let pending: Set<FleetDispatchState> = [.placing, .waitingRoom, .waitingWake, .heldLimit, .heldRestart, .preparing, .failed]
        let dayAgo = (now.timeIntervalSince1970 - 86_400) * 1000
        return source.fleet.records.compactMap { record in
            guard record.kind != .move, pending.contains(record.state), !threads.contains(record.id),
                  record.state != .failed || (record.updatedAt > dayAgo && !source.fleet.dismissed.contains(record.id)) else { return nil }
            let stage = FleetSentStage.of(record, viewer: source.localFleetID, macs: source.fleet.macs)
            let sender = record.parentAgentID.flatMap { id in
                record.parentHostID == source.localFleetID ? SidebarRowID.local(id) : source.hosts.first { $0.fleetID == record.parentHostID }
                    .map { .remote(RemoteAgentRef(hostID: $0.id, agentID: id)) }
            }
            let title = record.title.isEmpty ? "Untitled" : record.title
            let failed = stage.phase == .failed
            let words = [stage.tag, stage.words].compactMap { $0 }.joined(separator: ", ")
            var row = SidebarListRow(id: .dispatch(record.id), title: title, leading: .dot(AgentState(stage.dot)),
                                     accessory: .none, section: failed ? .done : .working,
                                     help: "\(title) · \(words)", accessibilityLabel: "\(title), \(words)",
                                     worktree: false, automation: nil, automationLive: false)
            row.subtitle = .init(words, tone: .init(stage.tone))
            // Finished: Done, and nothing marks it read (only Try again or Delete ends it).
            if failed { row.completion = 1 }
            var info = SidebarSentInfo(sender: sender, at: record.createdAt)
            info.hostName = record.targetHostName ?? record.targetHostID.flatMap { source.fleet.macs[$0] }
            info.status = record.state == .waitingWake ? "waiting" : stage.words
            return (row, info, record.updatedAt, record.spaceID)
        }
    }
}

public enum SidebarSent {
    /// The key a sender's open state is remembered under (`ShepherdViewModel.collapsedProjects`, with the other chevrons').
    public static func foldKey(_ row: SidebarRowID) -> String {
        switch row {
        case .local(let id): "sent.open:local:\(id.rawValue)"
        case .remote(let ref): "sent.open:remote:\(ref.hostID.uuidString):\(ref.agentID.rawValue)"
        case .design(let id): "sent.open:design:\(id.rawValue)"
        case .remoteDesign(let ref): "sent.open:design:\(ref.hostID.uuidString):\(ref.designID.rawValue)"
        case .dispatch(let id): "sent.open:dispatch:\(id.uuidString)"
        }
    }

    /// More than this many threads nested under one thread fold under it until it is opened or one of them is on screen.
    public static let foldsAbove = 2

    /// Places every thread another thread started among `lists` (the rows of one or more groups, in order) directly under the thread that started
    /// it, in the order they were started, working or finished: the group is one unit, placed where the starter's own state puts it, so a sent thread
    /// starting, finishing or being read never moves its starter or splits the group. One that asks you stays in Needs you as well; one that is pinned,
    /// or whose starter isn't among the rows, stays in its own group. Activity only: the Spaces tree keeps every thread in its own space.
    public static func arrange(_ lists: inout [[SidebarListRow]], by infos: [SidebarRowID: SidebarSentInfo]) {
        guard !infos.isEmpty else { return }
        let present = Set(lists.flatMap { $0.map(\.id) })
        var spaces: [SidebarRowID: SidebarListRow.ThreadSpace] = [:]
        for row in lists.joined() { spaces[row.id] = row.threadSpace }
        // The top of each chain of threads that started one another that this Mac can see.
        func root(of id: SidebarRowID) -> SidebarRowID? {
            var seen: Set<SidebarRowID> = [id]
            var top: SidebarRowID?
            var at = id
            while let sender = infos[at]?.sender, present.contains(sender), seen.insert(sender).inserted {
                top = sender
                at = sender
            }
            return top
        }
        // A thread that is pinned, or whose starter isn't here, stays in its group.
        func nests(_ row: SidebarListRow) -> Bool { !row.pinned && root(of: row.id) != nil }
        var children: [SidebarRowID: [(row: SidebarListRow, at: Double)]] = [:]
        for row in lists.joined() {
            guard let info = infos[row.id], nests(row), let top = root(of: row.id) else { continue }
            children[top, default: []].append((row, info.at))
        }
        // The tree is drawn flat. Keep the path to every live or unclassified descendant with it.
        var past = Set(lists.joined().compactMap { row in
            infos[row.id]?.settled == true && !row.pinned && row.section != .needsYou && row.section != .working
                && !row.orchestrator && nests(row) ? row.id : nil
        })
        for id in infos.keys where !past.contains(id) {
            var cursor = id
            while let parent = infos[cursor]?.sender, past.remove(parent) != nil { cursor = parent }
        }
        // Cleared quiet threads leave the lead's visible rows and counts; the raw lists keep them reachable.
        // Recents only, so unread (Done) and fresh (working) rows stay visible; ancestors of anything visible stay too.
        var hidden = Set(lists.joined().compactMap { row in
            infos[row.id]?.clearedQuiet == true && !row.pinned && row.section == .recents
                && !row.orchestrator && nests(row) ? row.id : nil
        })
        for id in infos.keys where !hidden.contains(id) {
            var cursor = id
            while let parent = infos[cursor]?.sender, hidden.remove(parent) != nil { cursor = parent }
        }
        // Count only the active branch in the sender's "sent, back" summary.
        var sentCount: [SidebarRowID: (sent: Int, back: Int)] = [:]
        for row in lists.joined() {
            guard !past.contains(row.id), !hidden.contains(row.id), let sender = infos[row.id]?.sender, present.contains(sender) else { continue }
            var count = sentCount[sender] ?? (0, 0)
            count.sent += 1
            if ![.working, .needsYou].contains(row.section), row.id.dispatchID == nil { count.back += 1 }
            sentCount[sender] = count
        }
        /// A sent thread's line replaces the Mac's tag: the Mac is in the words (FleetSidebar).
        func lined(_ row: SidebarListRow, nested: Bool) -> SidebarListRow {
            guard let info = infos[row.id], let line = nested ? info.line : info.alone ?? info.line, !line.isEmpty, row.subtitle == nil else { return row }
            var row = row
            row.subtitle = .init(line, tone: info.workTone ?? .init(info.tone), ownLine: info.ownLine)
            if row.section == .needsYou || info.spoken {
                let words = info.reason.isEmpty ? line : line + ": " + info.reason
                row.accessibilityLabel += ", " + words
                row.help += " · " + words
            }
            // The work says how it stands; its last turn's own "failed" beside "Needs you" would contradict it.
            if info.spoken, case .text = row.accessory { row.accessory = .none }
            if info.untimed, case .age = row.accessory { row.accessory = .none }
            if info.workTone == .attention { row.leading = .dot(.attention) }
            if case .tag = row.accessory { row.accessory = .none }
            return row
        }
        for list in lists.indices {
            var out: [SidebarListRow] = []
            for var row in lists[list] {
                let id = row.id
                if row.subtitle == nil, let count = sentCount[id] {
                    var words = count.back > 0 ? "\(count.sent) sent, \(count.back) back" : "\(count.sent) sent"
                    // A sender on another Mac names it first ("mini, 1 sent"), as the boards do, in place of its tag.
                    if case .tag(let mac) = row.accessory {
                        words = "\(mac), \(words)"
                        row.accessory = .none
                    }
                    row.subtitle = .init(words)
                    row.sentSummary = words.replacingOccurrences(of: ", ", with: " · ")
                    row.accessibilityLabel += ", " + words
                    row.help += " · " + words
                }
                // Still in its own group only where it waits on you.
                if infos[id] != nil, nests(row), row.section != .needsYou { continue }
                if let ordered = children[id]?.sorted(by: { $0.at < $1.at }) {
                    let active = ordered.filter { !past.contains($0.row.id) && !hidden.contains($0.row.id) }
                    let kids = active + ordered.filter { past.contains($0.row.id) }
                    let pastKey = "past." + foldKey(id)
                    row.hasBranch = !active.isEmpty
                    if active.count > foldsAbove { row.fold = SidebarFold(key: foldKey(id)) }
                    out.append(row)
                    for (index, child) in kids.enumerated() {
                        if index == active.count {
                            // The disclosure follows the last active row (or the lead if all are past), but still folds the lead's past work.
                            out[out.count - 1].pastDisclosure = .init(key: pastKey, count: kids.count - active.count, lead: id)
                        }
                        var nested = lined(child.row, nested: true)
                        if index >= active.count { nested.pastKey = pastKey }
                        // Chains draw flat, but a child inherits its immediate starter's space, not the root's.
                        if let sender = infos[nested.id]?.sender, let space = spaces[sender],
                           nested.threadSpace?.isSameProject(as: space) == true, let context = nested.context {
                            nested.context = .init(space: nil, engine: context.engine)
                        }
                        nested.continuesBranch = index + 1 < kids.count && index + 1 != active.count
                        if let info = infos[nested.id], let host = info.hostName, let status = info.status {
                            nested.childHost = host
                            nested.childStatus = .init(nested.section == .needsYou ? "asks you" : status,
                                                       tone: nested.subtitle?.tone == .failed ? .failed : .quiet)
                            if nested.section != .needsYou, let summary = nested.subtitle { nested.help += " · " + summary.text }
                        }
                        nested.fleetNested = true
                        nested.sentRoot = id
                        out.append(nested)
                    }
                    // Cleared quiet threads stay nested in the raw lists, after the past fold; presentation hides them.
                    for child in ordered where hidden.contains(child.row.id) {
                        var nested = lined(child.row, nested: true)
                        nested.clearedQuiet = true
                        nested.fleetNested = true
                        nested.sentRoot = id
                        out.append(nested)
                    }
                    continue
                }
                out.append(lined(row, nested: false))
            }
            lists[list] = out
        }
    }
}
