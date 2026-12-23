import Foundation
import ShepherdCore
import ShepherdProtocol

/// Who wrote in a working tree, and when: the evidence a turn's own files are cut by
/// (`TurnAttribution`). In memory, behind `ChangesService.writers`; every append is O(1)
/// and no git runs under its lock. Nothing is persisted: no turn spans a restart, so a record
/// settled before one keeps the files it was cut to. Turns do span an update taken in place, which
/// hands the log to the next build (`HostHandoff`).
struct WriterLog: Codable {
    /// One agent's turn, from the start of its baseline to the end of its end capture.
    struct Window: Codable, Equatable {
        var agent: AgentID
        var turn: UUID
        var cwd: String
        var interval: TurnAttribution.Interval
        /// What the turn's record was cut from, once it settled: a late writer re-cuts it.
        var settled: Settled?
    }

    struct Settled: Codable, Equatable {
        var startTree: String
        /// The working tree when the turn ended, whatever else wrote in it.
        var realEnd: String
        /// The paths of the files the record owns now. It only shrinks.
        var own: Set<String>
        /// `WriterLog.sequence` when it was cut: nothing newer, nothing to redo.
        var sequence: Int
    }

    /// An `edit` or `write` call, from its start to its end, as the host read the events.
    struct Call: Codable, Equatable {
        var id: String
        var agent: AgentID
        /// The turn it ran in, when the agent's turn was open.
        var turn: UUID?
        var cwd: String
        /// As pi received it, resolved against `cwd` only when it is classified.
        var path: String
        /// Its start already carries the lead.
        var interval: TurnAttribution.Interval
        /// Nil until it ends.
        var ok: Bool?
    }

    /// A subagent run of an agent, as its publisher last reported it: a writer that outlives the
    /// turn that started it, and whose files arrive up to seconds after it wrote them.
    struct Run: Codable, Equatable {
        /// The run's id and its attempt: a resume is a new stretch of the same run.
        var key: String
        var agent: AgentID
        /// Where it ran, or the agent's own directory for a publisher that names none.
        var cwd: String
        /// As the publisher stamped it, with no lead: open while the run lives.
        var interval: TurnAttribution.Interval
        /// The files it edited or wrote, as it named them (`runFiles` at most), resolved against
        /// `cwd` only when classified.
        var files: [String]
    }

    /// Shepherd writing files for the person: an Undo, a Redo, a Revert, a Save. Or, as a tree
    /// event, running something that rewrites a whole working tree under them: a branch switch,
    /// an update from the base, a commit that runs hooks.
    struct Span: Codable, Equatable {
        var id: UUID
        /// Absolute. None for a tree event.
        var paths: [String]
        /// The folder whose working tree a tree event rewrites; nil for a write of `paths`.
        var tree: String? = nil
        var interval: TurnAttribution.Interval
    }

    /// Items that had to be dropped while a turn could still need them, as far as they say where
    /// they wrote: one entry per folder.
    struct Loss: Codable, Equatable {
        /// The folder the dropped writers ran in; nil for files Shepherd wrote by absolute path.
        var cwd: String?
        var interval: TurnAttribution.Interval
        /// The paths they named, one for each parent folder as written: enough to tell whether
        /// any of them lands in a working tree.
        var paths: [String: String]
    }

    static let windowCap = 256
    static let callCap = 4_096
    static let spanCap = 512
    static let runCap = 512
    /// Most files a publisher lists for one run.
    static let runFiles = 32
    /// How long a closed item stays when nothing open or undoable could still be judged by it, ms.
    static let keep: Double = 3_600_000

    private(set) var windows: [Window] = []
    private(set) var calls: [Call] = []
    private(set) var spans: [Span] = []
    private(set) var runs: [Run] = []
    /// Stretches during which who wrote is unknown, in every folder.
    private(set) var lost: [TurnAttribution.Interval] = []
    /// What evictions dropped. Nil when nothing was, and in a log from a build that kept none.
    private(set) var lostIn: [Loss]?
    private(set) var sequence = 0
    private var prompts: [AgentID: Double] = [:]

    // MARK: Appends

    /// The host is about to hand `agent` a prompt: the turn it starts begins here.
    mutating func promptSent(_ agent: AgentID, at time: Double) { prompts[agent] = time }

    mutating func promptDiscarded(_ agent: AgentID) { prompts[agent] = nil }

    /// A turn started. Returns its interval.
    @discardableResult
    mutating func openWindow(agent: AgentID, turn: UUID, cwd: String, receivedAt time: Double) -> TurnAttribution.Interval {
        let interval = TurnAttribution.Interval(start: TurnAttribution.windowStart(promptedAt: prompts.removeValue(forKey: agent), receivedAt: time))
        windows.append(Window(agent: agent, turn: turn, cwd: cwd, interval: interval))
        sequence += 1
        trim()
        return interval
    }

    /// An edit or write call started. Returns its interval.
    @discardableResult
    mutating func startCall(id: String, agent: AgentID, cwd: String, path: String, receivedAt time: Double) -> TurnAttribution.Interval {
        let interval = TurnAttribution.Interval(start: time - TurnAttribution.lead)
        let turn = windows.last { $0.agent == agent && $0.interval.end == nil }?.turn
        calls.append(Call(id: id, agent: agent, turn: turn, cwd: cwd, path: path, interval: interval))
        sequence += 1
        trim()
        return interval
    }

    mutating func endCall(id: String, agent: AgentID, ok: Bool, at time: Double) {
        guard let index = calls.lastIndex(where: { $0.id == id && $0.agent == agent && $0.interval.end == nil }) else { return }
        calls[index].interval.end = max(time, calls[index].interval.start)
        calls[index].ok = ok
    }

    /// Shepherd is about to write `paths` (absolute) for the person, or to rewrite the working
    /// tree of `tree`. Returns its interval.
    @discardableResult
    mutating func beginSpan(_ id: UUID, paths: [String], tree: String? = nil, at time: Double) -> TurnAttribution.Interval {
        let interval = TurnAttribution.Interval(start: time)
        spans.append(Span(id: id, paths: paths, tree: tree, interval: interval))
        sequence += 1
        trim()
        return interval
    }

    mutating func endSpan(_ id: UUID, at time: Double) {
        guard let index = spans.lastIndex(where: { $0.id == id && $0.interval.end == nil }) else { return }
        spans[index].interval.end = max(time, spans[index].interval.start)
    }

    /// `agent` published its subagent rows, all of them. `parent` is the agent's own directory,
    /// for a row that names none. Returns the intervals of the runs that are new or now reach
    /// further than before: a settled turn they overlap may have to be re-cut. A row that
    /// dropped out of the publication while open ended when it was published without it.
    @discardableResult
    mutating func noteRuns(_ agent: AgentID, rows: [ChildRun], parent: String?, at time: Double) -> [TurnAttribution.Interval] {
        var known: [String: Int] = [:]
        for index in runs.indices where runs[index].agent == agent { known[runs[index].key] = index }
        var seen: Set<String> = []
        var arrived: [TurnAttribution.Interval] = []
        for row in rows {
            let key = row.id + "@" + (row.attempt ?? "")
            seen.insert(key)
            guard let cwd = row.cwd ?? parent else { continue }
            let before = known[key].map { runs[$0] }
            let start = row.startedAt ?? before?.interval.start ?? time - TurnAttribution.lead
            let end = row.isTerminal ? max(row.endedAt ?? before?.interval.end ?? time, start) : nil
            let run = Run(key: key, agent: agent, cwd: cwd, interval: .init(start: start, end: end),
                          files: (row.files ?? []).prefix(Self.runFiles).map(\.path))
            if let index = known[key] {
                runs[index] = run
            } else {
                known[key] = runs.count
                runs.append(run)
            }
            if let before, before.files == run.files, before.cwd == run.cwd, before.interval.start == start,
               before.interval.end == nil || end != nil {
                continue
            }
            arrived.append(run.interval)
        }
        for index in runs.indices where runs[index].agent == agent && runs[index].interval.end == nil && !seen.contains(runs[index].key) {
            runs[index].interval.end = max(time, runs[index].interval.start)
        }
        if !arrived.isEmpty { sequence += 1 }
        trim()
        return arrived
    }

    /// The turn's end capture finished (or it never began): the window closes, and so does any
    /// call of the turn that never reported its end.
    mutating func closeWindow(turn: UUID, at time: Double) {
        guard let index = windows.lastIndex(where: { $0.turn == turn }) else { return }
        if windows[index].interval.end == nil {
            windows[index].interval.end = max(time, windows[index].interval.start)
            sequence += 1
        }
        for i in calls.indices where calls[i].turn == turn && calls[i].interval.end == nil {
            calls[i].interval.end = max(time, calls[i].interval.start)
        }
    }

    /// The agent is gone, or its pi exited: whatever it had open ends now. Windows, calls and
    /// runs stay in the log: a deleted agent's leftover edits keep another agent's overlapping turn shared.
    mutating func agentEnded(_ agent: AgentID, at time: Double) {
        prompts[agent] = nil
        for i in windows.indices where windows[i].agent == agent && windows[i].interval.end == nil {
            windows[i].interval.end = max(time, windows[i].interval.start)
            sequence += 1
        }
        for i in calls.indices where calls[i].agent == agent && calls[i].interval.end == nil {
            calls[i].interval.end = max(time, calls[i].interval.start)
        }
        for i in runs.indices where runs[i].agent == agent && runs[i].interval.end == nil {
            runs[i].interval.end = max(time, runs[i].interval.start)
        }
    }

    /// The agent was deleted with its records: its windows stay as evidence for the turns they
    /// overlapped, but nothing is left to re-cut.
    mutating func forget(_ agent: AgentID) {
        for i in windows.indices where windows[i].agent == agent { windows[i].settled = nil }
    }

    /// The turn's record was cut from the log as it stood at `settled.sequence`.
    mutating func settle(turn: UUID, _ settled: Settled) {
        guard let index = windows.lastIndex(where: { $0.turn == turn }) else { return }
        windows[index].settled = settled
    }

    // MARK: Another build

    /// This build took over from the one that kept the log. `running` are the turns recorded as
    /// running; `logged` is false when that build handed no log over.
    mutating func takeOver(running: [(agent: AgentID, record: TurnRecord)], logged: Bool, at time: Double) {
        // Whoever began these (an app's connection, a host task) is gone, and nobody will end them.
        for i in spans.indices where spans[i].interval.end == nil { spans[i].interval.end = max(time, spans[i].interval.start) }
        var unknownSince: Double?
        for (agent, record) in running {
            if record.turn.endedAt != nil {
                // Its end capture went with that build.
                closeWindow(turn: record.turn.id, at: time)
            } else if !logged {
                let start = TurnAttribution.windowStart(promptedAt: nil, receivedAt: record.turn.startedAt)
                windows.append(Window(agent: agent, turn: record.turn.id, cwd: record.cwd, interval: .init(start: start)))
                unknownSince = min(unknownSince ?? start, start)
                sequence += 1
            }
        }
        // Who wrote during those turns before now is unknown: they own nothing.
        if let unknownSince { lost.append(.init(start: unknownSince, end: max(time, unknownSince))) }
    }

    /// Ends whatever the agents outside `agents` had open: they were not handed over.
    mutating func endAgents(except agents: Set<AgentID>, at time: Double) {
        let logged = Set(windows.map(\.agent) + calls.map(\.agent) + runs.map(\.agent))
        for agent in logged.subtracting(agents) { agentEnded(agent, at: time) }
    }

    // MARK: Questions

    /// The agents whose latest turn is settled and overlaps `interval`: a writer that arrived
    /// late may have mixed their files. By time only; the working tree is not looked at.
    func affectedAgents(by interval: TurnAttribution.Interval, excluding agent: AgentID?, now: Double) -> [AgentID] {
        var seen: Set<AgentID> = []
        var affected: [AgentID] = []
        for window in windows.reversed() where seen.insert(window.agent).inserted {
            if window.agent != agent, window.settled != nil, window.interval.overlaps(interval, now: now) { affected.append(window.agent) }
        }
        return affected
    }

    // MARK: Bounds

    /// Each agent's latest turn (the only one Undo can reach) and every open one.
    private func protected() -> [Window] {
        var seen: Set<AgentID> = []
        var kept: [Window] = []
        for window in windows.reversed() where seen.insert(window.agent).inserted || window.interval.end == nil {
            kept.append(window)
        }
        return kept
    }

    /// The protected windows' stretches, joined so that an eviction asks each item in log time.
    private struct Reach {
        private let windows: [Window]
        private let all: [(start: Double, end: Double)]
        private var near: [String: [(start: Double, end: Double)]] = [:]

        init(_ windows: [Window]) {
            self.windows = windows
            all = Self.joined(windows)
        }

        private static func joined(_ windows: [Window]) -> [(start: Double, end: Double)] {
            var joined: [(start: Double, end: Double)] = []
            for interval in windows.map(\.interval).sorted(by: { $0.start < $1.start }) {
                let end = interval.end ?? .greatestFiniteMagnitude
                if let last = joined.last, interval.start <= last.end {
                    joined[joined.count - 1].end = max(last.end, end)
                } else {
                    joined.append((interval.start, end))
                }
            }
            return joined
        }

        private static func overlaps(_ joined: [(start: Double, end: Double)], _ interval: TurnAttribution.Interval) -> Bool {
            var low = 0, high = joined.count
            while low < high {
                let middle = (low + high) / 2
                if joined[middle].end > interval.start { high = middle } else { low = middle + 1 }
            }
            return low < joined.count && joined[low].start < (interval.end ?? .greatestFiniteMagnitude)
        }

        func overlaps(_ interval: TurnAttribution.Interval) -> Bool { Self.overlaps(all, interval) }

        /// Whether a protected window in `folder`, above it or below it overlaps `interval`.
        mutating func overlaps(_ interval: TurnAttribution.Interval, near folder: String) -> Bool {
            if let known = near[folder] { return Self.overlaps(known, interval) }
            func holds(_ outer: String, _ inner: String) -> Bool { inner == outer || inner.hasPrefix(outer + "/") }
            let joined = Self.joined(windows.filter { holds($0.cwd, folder) || holds(folder, $0.cwd) })
            near[folder] = joined
            return Self.overlaps(joined, interval)
        }
    }

    /// Drops items over `cap`, the oldest of these first: one no protected window overlaps; one
    /// that ran in an unrelated folder; any other; one still open. A `kept` item never goes, and
    /// takes no room under the cap: a host full of idle threads would leave none for the rest.
    private static func evict<Item>(_ items: inout [Item], cap: Int, reach: inout Reach, lostIn: inout [Loss]?,
                                    kept: (Item) -> Bool, interval: (Item) -> TurnAttribution.Interval,
                                    folders: (Item) -> [String], loss: (Item) -> (cwd: String?, paths: [String])) {
        var spare = items.count(where: { !kept($0) }) - cap
        while spare > 0 {
            var clear: Int?, elsewhere: Int?, closed: Int?, open: Int?
            for index in items.indices where !kept(items[index]) {
                let when = interval(items[index])
                if when.end == nil {
                    open = open ?? index
                } else if !reach.overlaps(when) {
                    clear = index
                    break
                } else {
                    closed = closed ?? index
                    if elsewhere == nil, !folders(items[index]).contains(where: { reach.overlaps(when, near: $0) }) { elsewhere = index }
                }
            }
            guard let index = clear ?? elsewhere ?? closed ?? open else { return }
            let item = items.remove(at: index)
            spare -= 1
            let when = interval(item)
            // Nothing was safe to drop: note where it wrote, for the turns it could judge.
            if reach.overlaps(when) {
                let (cwd, paths) = loss(item)
                record(cwd: cwd, paths: paths, interval: when, in: &lostIn)
            }
        }
    }

    private static func record(cwd: String?, paths: [String], interval: TurnAttribution.Interval, in losses: inout [Loss]?) {
        var list = losses ?? []
        let index = list.firstIndex { $0.cwd == cwd } ?? list.count
        if index == list.count { list.append(Loss(cwd: cwd, interval: interval, paths: [:])) }
        list[index].interval.start = min(list[index].interval.start, interval.start)
        list[index].interval.end = list[index].interval.end.flatMap { end in interval.end.map { max(end, $0) } }
        for path in paths { list[index].paths[(path as NSString).deletingLastPathComponent] = path }
        losses = list
    }

    private mutating func trim() {
        guard windows.count > Self.windowCap || calls.count > Self.callCap || spans.count > Self.spanCap || runs.count > Self.runCap else { return }
        let protected = protected()
        let turns = Set(protected.map(\.turn))
        var reach = Reach(protected)
        // An open window or run and an agent's latest window stay. The caps count only what can
        // go; the agents and their live runs bound the rest.
        Self.evict(&windows, cap: Self.windowCap, reach: &reach, lostIn: &lostIn, kept: { turns.contains($0.turn) },
                   interval: { $0.interval }, folders: { [$0.cwd] }, loss: { ($0.cwd, []) })
        Self.evict(&calls, cap: Self.callCap, reach: &reach, lostIn: &lostIn, kept: { _ in false },
                   interval: { $0.interval }, folders: { [$0.cwd] }, loss: { ($0.cwd, [$0.path]) })
        Self.evict(&spans, cap: Self.spanCap, reach: &reach, lostIn: &lostIn, kept: { _ in false },
                   interval: { $0.interval }, folders: { $0.tree.map { [$0] } ?? $0.paths }, loss: { ($0.tree, $0.paths) })
        Self.evict(&runs, cap: Self.runCap, reach: &reach, lostIn: &lostIn, kept: { $0.interval.end == nil },
                   interval: { $0.interval }, folders: { [$0.cwd] }, loss: { ($0.cwd, $0.files) })
    }

    /// Drops what ended over an hour ago and before every open and undoable turn began.
    mutating func prune(now: Double) {
        let cutoff = min(now - Self.keep, protected().map(\.interval.start).min() ?? .greatestFiniteMagnitude)
        func stale(_ interval: TurnAttribution.Interval) -> Bool { interval.end.map { $0 < cutoff } ?? false }
        windows.removeAll { stale($0.interval) }
        calls.removeAll { stale($0.interval) }
        spans.removeAll { stale($0.interval) }
        runs.removeAll { stale($0.interval) }
        lost.removeAll { stale($0) }
        lostIn?.removeAll { stale($0.interval) }
        if lostIn?.isEmpty == true { lostIn = nil }
    }
}

// MARK: - The service's side

extension ChangesService {
    static func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

    /// Takes up the writer log of the build this host took over from, nil from one that hands
    /// none over. Before anything can write in it: the server's init.
    func adopt(_ log: WriterLog?) {
        let running = turnStore.running()
        writers.withValue { current in
            if let log { current = log }
            current.takeOver(running: running, logged: log != nil, at: Self.nowMs())
        }
    }

    /// Server queue. The host is about to prompt `agentID`: the turn it starts begins now,
    /// before any write the prompt can cause.
    func promptSent(agentID: AgentID, at time: Double = ChangesService.nowMs()) {
        writers.withValue { $0.promptSent(agentID, at: time) }
    }

    /// The prepared turn was dropped: no turn starts from this prompt.
    func promptDiscarded(agentID: AgentID) {
        writers.withValue { $0.promptDiscarded(agentID) }
    }

    /// Server queue: pi began an `edit` or `write` of `path` for `agentID`.
    func callStarted(agentID: AgentID, callID: String, path: String, at time: Double = ChangesService.nowMs()) {
        guard let cwd = agentContext(agentID)?.cwd else { return }
        let interval = writers.withValue { $0.startCall(id: callID, agent: agentID, cwd: cwd, path: path, receivedAt: time) }
        reclassifyAffected(by: interval, excluding: agentID, now: time)
    }

    /// Server queue: the call ended. A call pi stopped has not succeeded.
    func callEnded(agentID: AgentID, callID: String, ok: Bool, at time: Double = ChangesService.nowMs()) {
        writers.withValue { $0.endCall(id: callID, agent: agentID, ok: ok, at: time) }
    }

    /// Server queue: the agent's pi exited, or the agent was deleted. Its log entries stay.
    func agentEnded(_ agentID: AgentID, at time: Double = ChangesService.nowMs()) {
        writers.withValue { $0.agentEnded(agentID, at: time) }
    }

    /// Server queue: `agentID` published its subagent runs (a full replacement). A run is a writer
    /// that outlives the turn that started it and is published seconds after it wrote, so one that
    /// reaches a turn other agents already settled re-cuts it.
    func noteChildren(agentID: AgentID, runs: [ChildRun], at time: Double = ChangesService.nowMs()) {
        let parent = agentContext(agentID)?.cwd
        for interval in writers.withValue({ $0.noteRuns(agentID, rows: runs, parent: parent, at: time) }) {
            reclassifyAffected(by: interval, excluding: agentID, now: time)
        }
    }

    /// Shepherd is about to write `paths` (relative to `repository`) for the person; close the
    /// returned span with `endWrite` once the last one is written.
    func beginWrite(_ repository: Repository, paths: [String]) -> UUID {
        beginSpan(UUID(), paths: paths.map { repository.root + "/" + $0 })
    }

    /// The same for `paths` as the writer names them (absolute, through any symlink): this Mac's
    /// app saving or reverting a file, or a paired device's Save. A path counts where git sees it
    /// (its folder resolved) and, when it is a symlink, where the write lands.
    @discardableResult
    func beginWrite(_ id: UUID = UUID(), absolute paths: [String]) -> UUID {
        beginSpan(id, paths: paths.flatMap(Self.spanPaths))
    }

    /// Shepherd is about to run something for the person that rewrites the working tree of `cwd`
    /// (a branch switch, an update from the base, an abort, a commit that runs hooks). A turn that
    /// ran there meanwhile can't tell its files from the operation's: it is shared, and owns only
    /// the files its own edit and write calls named. Close it with `endWrite`.
    @discardableResult
    func beginTreeEvent(_ id: UUID = UUID(), cwd: String) -> UUID {
        beginSpan(id, paths: [], tree: cwd)
    }

    private func beginSpan(_ id: UUID, paths: [String], tree: String? = nil) -> UUID {
        let time = Self.nowMs()
        let interval = writers.withValue { $0.beginSpan(id, paths: paths, tree: tree, at: time) }
        reclassifyAffected(by: interval, excluding: nil, now: time)
        return id
    }

    private static func spanPaths(_ path: String) -> [String] {
        let name = (path as NSString).lastPathComponent
        let parent = Self.realPath((path as NSString).deletingLastPathComponent)
        let beside = parent == "/" ? "/" + name : parent + "/" + name
        let through = Self.realPath(path)
        return through == beside ? [beside] : [beside, through]
    }

    /// Server's `changesWriteBegan` from this Mac's app: `paths` it is about to write, or none
    /// for a tree event in the agent's working tree. `id` is the app's. The tree is the agent's
    /// own, as the app's branch actions and commits run in it; one that ran in another
    /// repository would need to name it.
    func personWriteBegan(_ id: UUID, agentID: AgentID, paths: [String]?) throws {
        guard let paths else {
            beginTreeEvent(id, cwd: try context(agentID, cwd: nil).cwd)
            return
        }
        guard !paths.isEmpty, paths.count <= Self.personWritePaths,
              paths.allSatisfy({ $0.hasPrefix("/") && $0.utf8.count <= 4096 && !$0.contains("\0") }) else {
            throw ChangesError(ChangesError.invalid, "Not files of this Mac.")
        }
        beginWrite(id, absolute: paths)
    }

    /// Most files one write the app reports may name.
    static let personWritePaths = 64

    func endWrite(_ id: UUID) {
        let time = Self.nowMs()
        writers.withValue { $0.endSpan(id, at: time) }
    }

    /// Queues a re-cut for each agent whose settled turn the new item overlaps in time. The
    /// work runs on the agent's capture queue, once however many writers arrive meanwhile.
    func reclassifyAffected(by interval: TurnAttribution.Interval, excluding agent: AgentID?, now: Double) {
        for affected in writers.withValue({ $0.affectedAgents(by: interval, excluding: agent, now: now) }) {
            queueReclassify(affected)
        }
    }

    func queueReclassify(_ agentID: AgentID) {
        guard reclassifying.withValue({ $0.insert(agentID).inserted }) else { return }
        captureQueue(agentID).async { [self] in
            reclassifying.withValue { $0.remove(agentID) }
            _ = try? reclassify(agentID: agentID)
        }
    }
}
