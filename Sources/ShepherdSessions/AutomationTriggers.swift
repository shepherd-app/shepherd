import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The caller has already recorded this launch failure in the history.
struct RecordedAutomationFailure: Error, CustomStringConvertible {
    let description: String
    var startup: AutomationStartup?
}

/// Fires triggered automations: it ticks a schedule clock and polls GitHub through the user's
/// `gh`, keeps each automation's pending events, dedupe keys and cursors in
/// `automation-triggers.json`, and starts runs through the host (the app) under each
/// automation's limits. No model is involved until a run starts.
///
/// Bounds: runs at once and per day per automation,
/// a 5-minute minimum schedule gap, 60 s between GitHub checks of a repository, pending events
/// expire after 7 days, dedupe keys after 30, and catch-up after downtime reaches back 24 hours.
/// A lasting error pauses the automation instead of retrying; passing errors back off to 30 min.
///
/// Goal loops are watched on the same clock: their metric is read on its interval (and before
/// Suggest and Reflect, `readNow`), a reading that slips starts a cycle (`onSlip`), an ended cycle
/// starts the next (`continues`) up to the daily cap, three failed readings in a row pause the
/// loop, and at 09:00 the day's digest is built and posted when something changed. Their MCP
/// sources are polled on their own intervals (`LoopMCPSource`): new items go to the loop's inbox and,
/// with the signal trigger on, start a cycle; the ids seen and when each source last polled are
/// kept per loop, so a restart signals nothing twice.
public actor AutomationTriggers {
    public static let pollInterval: TimeInterval = 60
    public static let tickInterval: TimeInterval = 15
    public static let catchUpWindow: TimeInterval = 24 * 3600
    /// How far before the last check a repository is read again, for a clock that differs from GitHub's.
    static let readOverlap: TimeInterval = 5 * 60
    public static let pendingLifetime: TimeInterval = 7 * 24 * 3600
    public static let seenLifetime: TimeInterval = 30 * 24 * 3600
    public static let maxBackoff: TimeInterval = 30 * 60
    /// Pending events kept per automation; the oldest go first past it.
    public static let pendingLimit = 100
    /// Times one event's run may fail to start before it is dropped with a failed run.
    public static let startAttempts = 2
    /// Failed metric readings in a row that pause a Goal loop.
    public static let readingFailureLimit = 3
    /// A reading this recent is reused instead of read again (`readNow`).
    public static let freshReading: TimeInterval = 60

    /// Claim-time authority a triggered start carries to creation: the claim epoch when its
    /// event was claimed. Stop/Delete pauses (bumping the epoch), so a launch that claimed
    /// before the stop but captures its stop fence after is still refused at creation.
    public struct LaunchAuthority: Sendable {
        public var epoch: UInt64
        public init(epoch: UInt64) { self.epoch = epoch }
    }

    /// What the engine needs from the app. Every closure may be called from any task.
    public struct Host: Sendable {
        /// Every automation, as currently saved.
        public var automations: @Sendable () async -> [Automation]
        /// The event ids (nil for an event-less run) of the automation's runs still going.
        public var liveRuns: @Sendable (AutomationID) async -> [String?]
        /// A `.thread` destination's state.
        public var threadState: @Sendable (AgentID) async -> ThreadState
        /// Start one run. New-thread destinations get one event (or none: Run now); a thread
        /// destination gets every event delivered at once.
        public var start: @Sendable (Automation, [AutomationEvent], LaunchAuthority) async throws -> Void
        var reviewedStart: (@Sendable (Automation, [AutomationEvent], AutomationDeliveryScope, LaunchAuthority) async throws -> Void)?
        var validateDelivery: (@Sendable (AutomationDeliveryScope) async throws -> Void)?
        /// Record a run that never started.
        public var recordFailure: @Sendable (AutomationID, AutomationEvent?, String) async -> Void
        public var notify: @Sendable (_ title: String, _ body: String) async -> Void
        /// Status changed (the app redraws; remote clients read it on request).
        public var changed: @Sendable () -> Void
        /// Why runs must wait (a Project paused), nil when they may start. Events keep queueing.
        public var holdReason: @Sendable (Automation) async -> String?
        /// A Goal loop's metric was read (a value or a failure). The cycle runtime listens; nothing does by default.
        public var loopReading: @Sendable (AutomationID, LoopReading) async -> Void = { _, _ in }

        public init(automations: @escaping @Sendable () async -> [Automation],
                    liveRuns: @escaping @Sendable (AutomationID) async -> [String?],
                    threadState: @escaping @Sendable (AgentID) async -> ThreadState,
                    start: @escaping @Sendable (Automation, [AutomationEvent], LaunchAuthority) async throws -> Void,
                    recordFailure: @escaping @Sendable (AutomationID, AutomationEvent?, String) async -> Void,
                    notify: @escaping @Sendable (String, String) async -> Void,
                    changed: @escaping @Sendable () -> Void = {},
                    holdReason: @escaping @Sendable (Automation) async -> String? = { _ in nil }) {
            self.holdReason = holdReason
            self.automations = automations
            self.liveRuns = liveRuns
            self.threadState = threadState
            self.start = start
            self.recordFailure = recordFailure
            self.notify = notify
            self.changed = changed
        }
    }

    public enum ThreadState: Sendable { case idle, busy, gone }

    /// What Goal loops' metrics and digests need from the app: their files (`LoopStore`, on the
    /// server queue) and their banners. Until it is installed (`installLoops`) no metric is read
    /// and no digest is built.
    public struct LoopHost: Sendable {
        /// Saves a reading, and the journal entries it made, in the loop's files.
        public var record: @Sendable (AutomationID, LoopReading, [LoopJournalEntry]) async -> Void
        /// The loop's cycles, oldest first (none while they can't be read).
        public var cycles: @Sendable (AutomationID) async -> [LoopCycle]
        /// Its journal and readings at or after `since`, and its cycles.
        public var history: @Sendable (AutomationID, _ since: Double) async -> LoopHistory
        public var saveDigest: @Sendable (LoopDigest) async -> Void
        /// A loop's banner on this Mac and its phones; `kind` says what it is about.
        public var notify: @Sendable (AutomationID, _ title: String, _ body: String, AutomationNotifyKind) async -> Void
        /// Drops a signal (an MCP source's new item) in the loop's inbox for its next Suggest.
        public var signal: @Sendable (AutomationID, _ name: String, _ text: String) async -> Void = { _, _, _ in }
        /// Where the loop's MCP calls run, with the MCP servers' Keychain values; nil while
        /// Settings ▸ Pi ▸ MCP servers is off.
        public var mcpContext: @Sendable (Automation) async -> LoopMCP.Context? = { automation in
            LoopMCP.Context(directory: automation.cwd, space: automation.cwd)
        }

        public init(record: @escaping @Sendable (AutomationID, LoopReading, [LoopJournalEntry]) async -> Void,
                    cycles: @escaping @Sendable (AutomationID) async -> [LoopCycle],
                    history: @escaping @Sendable (AutomationID, Double) async -> LoopHistory,
                    saveDigest: @escaping @Sendable (LoopDigest) async -> Void,
                    notify: @escaping @Sendable (AutomationID, String, String, AutomationNotifyKind) async -> Void) {
            self.record = record
            self.cycles = cycles
            self.history = history
            self.saveDigest = saveDigest
            self.notify = notify
        }
    }

    /// Reads GitHub. The default runs `gh`; tests pass a stand-in.
    public struct Source: Sendable {
        /// The repository's items, reaching back to at least `since`.
        public var activity: @Sendable (_ repo: String, _ since: Date) async throws -> [GitHubItem]
        /// "owner/name" of a directory's `origin`, nil when it has none on GitHub.
        public var originRepo: @Sendable (_ directory: String) async -> String?
        /// Reads a Goal loop's metric in its directory. Until a reader is installed every reading
        /// fails, so nothing reads a metric by default.
        public var readMetric: @Sendable (_ metric: LoopMetricSpec, _ directory: String) async throws(SourceError) -> Double = { (_, _) throws(SourceError) in
            // Swift 6.3 (Xcode 26) infers an untyped `throws` for a closure that doesn't name its error type.
            throw SourceError("This host can't read loop metrics yet.", permanent: true)
        }
        /// Calls a tool of one of a Goal loop's MCP servers (an MCP metric, an MCP source).
        public var callMCP: LoopMCP.Caller = { _, _ throws(LoopMCP.Failure) in
            throw LoopMCP.Failure("This host can't call MCP servers.", permanent: true)
        }

        public init(activity: @escaping @Sendable (String, Date) async throws -> [GitHubItem],
                    originRepo: @escaping @Sendable (String) async -> String?) {
            self.activity = activity
            self.originRepo = originRepo
        }
    }

    /// A GitHub read that failed. `permanent` pauses the automation; anything else backs off.
    public struct SourceError: Error, CustomStringConvertible, Equatable {
        public var description: String
        public var permanent: Bool
        public var retryAfter: TimeInterval?
        public init(_ description: String, permanent: Bool, retryAfter: TimeInterval? = nil) {
            self.description = description
            self.permanent = permanent
            self.retryAfter = retryAfter
        }
    }

    typealias Damaged = AutomationFileDamage

    struct Pending: Codable, Hashable {
        var event: AutomationEvent
        var attempts = 0
        var queuedAt: Double
    }

    struct Window: Codable, Hashable {
        var start: Double
        var end: Double?
    }

    struct Record: Codable {
        /// The trigger configuration the cursors below belong to; a change rebaselines.
        var fingerprint = ""
        /// Nothing that happened at or before this ever fires (enable, edit, first sight).
        var baselineAt: Double = 0
        /// Nothing on GitHub at or before this fires: set by a resume, which leaves `baselineAt`
        /// to a Goal loop's "Continue" when every trigger was paused.
        var githubSince: Double?
        var lastCheckedAt: Double?
        var seen: [String: Double] = [:]
        var pending: [Pending] = []
        var nextRunAt: Double?
        /// Paused by the user ("") or by a lasting error (its reason).
        var pausedReason: String?
        var failures = 0
        var retryAt: Double?
        var retryReason: String?
        var starts: [Double] = []
        var capNotifiedDay: String?
        /// Last head commit per pull request ("owner/name#12").
        var heads: [String: String] = [:]
        /// This automation's own runs per item: activity inside one never fires another run.
        var windows: [String: Window] = [:]
        /// Why runs are waiting (`Host.holdReason`), as of the last tick.
        var heldReason: String?
        /// A Goal loop's metric and continue state; nil for a Run loop, so its record reads as before.
        var watch: LoopWatch?
        /// A Goal loop's MCP sources by `LoopMCPSource.fingerprint`; nil without any.
        var sources: [String: SourceCursor]?
    }

    /// Where one MCP source stands: the ids it has seen and when it last answered.
    struct SourceCursor: Codable, Hashable {
        /// Item id → when it was first seen. The newest `seenLimit` are kept.
        var seen: [String: Double] = [:]
        /// When the last poll that answered began; `{{since}}` reaches back from it.
        var lastPolledAt: Double?
        var nextPollAt: Double?
        /// Failed polls in a row; `readingFailureLimit` of them pause the loop.
        var failures = 0
        var problem: String?
    }

    /// Ids a source remembers: a tool that lists more than this many items at once may signal an old one again.
    static let seenLimit = 1000

    /// A Goal loop's metric and "Continue" state.
    struct LoopWatch: Codable, Hashable {
        /// The metric and folder the state below belongs to; a change starts over.
        var fingerprint = ""
        var nextReadingAt: Double?
        /// Failed readings in a row; `readingFailureLimit` of them pause the loop.
        var failures = 0
        var goalState: LoopGoalState?
        /// The newest reading with a value.
        var last: LoopReading?
        /// The reading before the last Reflect: one `slipPercent` worse than it is a slip too.
        var baseline: Double?
        /// The end of the newest cycle "Continue" has looked at.
        var continuedAfter: Double?
    }

    struct File: Codable {
        var version = 1
        var allPaused = false
        var records: [String: Record] = [:]
        /// The local day ("2026-12-07") the Goal loops' digest was last due.
        var digestDay: String?
        /// The zone the saved `nextRunAt`s were planned in; absent in older files.
        var timeZone: String?
    }

    /// A banner to post once the state is saved; a loop's carries its kind.
    struct Note {
        var title: String
        var body: String
        var loop: (id: AutomationID, kind: AutomationNotifyKind)?
    }

    private let url: URL
    private var source: Source
    private var clock: @Sendable () -> Date

    /// Tests only: stub GitHub reads and control time.
    func setTestSource(_ source: Source) { self.source = source }
    func setTestClock(_ clock: @escaping @Sendable () -> Date) { self.clock = clock }
    /// The host's calendar as of the last tick or status: the Mac's zone can change under a running host.
    private var calendar: Calendar
    private let currentCalendar: @Sendable () -> Calendar
    private var host: Host?
    private var loopHost: LoopHost?
    private var file = File()
    /// The last accepted state, without any uncommitted tick changes. Nil if the startup read failed.
    private var lastGoodFile: File?
    /// Blocks writes and starts until a tick can recover the file.
    private var damage: Damaged?
    /// Notes to post once the tick's state is saved.
    private var outbox: [Note] = []
    private var loop: Task<Void, Never>?
    private var tickDay: String?
    private var origins: [String: String?] = [:]
    /// Each repository's last read this tick round and how far back it went, shared by automations watching it.
    private var reads: [String: (at: Date, since: Date, result: Result<[GitHubItem], SourceError>)] = [:]
    /// Claim epochs by automation, bumped on pause: a launch carries its claim's epoch and
    /// creation refuses it when a Stop/Delete landed since. Memory-only: no launch survives a restart.
    private var claimEpoch: [String: UInt64] = [:]

    public init(url: URL, source: Source = .gh(), clock: @escaping @Sendable () -> Date = { Date() },
                calendar: Calendar? = nil, currentCalendar: (@Sendable () -> Calendar)? = nil) {
        self.url = url
        self.source = source
        self.clock = clock
        let current: @Sendable () -> Calendar
        if let currentCalendar {
            current = currentCalendar
        } else if let calendar {
            current = { calendar }
        } else {
            current = { Self.hostCalendar() }
        }
        self.currentCalendar = current
        self.calendar = current()
        switch PersistedFile<File>.load(from: url) {
        case .loaded(let file):
            self.file = file
            lastGoodFile = file
        case .missing:
            lastGoodFile = file
        case .damaged(let original, let error):
            damage = Self.readDamage(at: url, original: original, error: error)
        }
    }

    /// The Mac's calendar and zone as they are now. The host runs no run loop, so Foundation's
    /// cached zone is dropped by hand.
    private static func hostCalendar() -> Calendar {
        NSTimeZone.resetSystemTimeZone()
        var calendar = Calendar.current
        calendar.timeZone = TimeZone.current
        return calendar
    }

    public func install(_ host: Host) async {
        let initialDamage = self.host == nil && damage != nil
        self.host = host
        if initialDamage { await Self.notifyDamage(to: host) }
    }

    /// Starts watching Goal loops' metrics and building their digest.
    public func installLoops(_ loops: LoopHost) {
        loopHost = loops
    }

    /// Starts ticking (the app, once its workspace is adopted). Tests call `tick()` instead.
    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(Self.tickInterval))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: Status and controls

    public func status(of automation: Automation) -> AutomationTriggerStatus {
        calendar = currentCalendar()
        if let damage {
            return AutomationTriggerStatus(state: automation.enabled ? .paused : .off, reason: damage.description,
                                           allPaused: true, timeZone: calendar.timeZone.identifier, storageDamaged: true)
        }
        let record = file.records[automation.id.rawValue] ?? Record()
        let now = clock()
        var status = AutomationTriggerStatus(
            state: .active, pending: record.pending.map(\.event), nextRunAt: record.nextRunAt,
            lastCheckedAt: record.lastCheckedAt, runsToday: runsToday(record, now: now), allPaused: file.allPaused,
            timeZone: calendar.timeZone.identifier)
        if !automation.enabled {
            status.state = .off
        } else if file.allPaused {
            status.state = .paused
            status.reason = "All triggers are paused."
        } else if let reason = record.pausedReason {
            status.state = .paused
            status.reason = reason.isEmpty ? nil : reason
        } else if automation.projectID != nil, automation.isTriggered, !projectExecution {
            status.state = .paused
            status.reason = "Project triggers start runs through the Project's execution."
        } else if let held = record.heldReason {
            status.state = .paused
            status.reason = held
        } else if let retryAt = record.retryAt, retryAt > now.timeIntervalSince1970 {
            status.state = .retrying
            status.reason = record.retryReason
            status.retryAt = retryAt
        }
        let sources = Self.mcpSources(automation)
        if !sources.isEmpty {
            status.sources = sources.map { source in
                let cursor = record.sources?[source.fingerprint]
                return LoopSourceStatus(server: source.call.server, tool: source.call.tool, lastPolledAt: cursor?.lastPolledAt,
                                        nextPollAt: cursor?.nextPollAt, seen: cursor?.seen.count ?? 0,
                                        failures: cursor?.failures ?? 0, problem: cursor?.problem)
            }
        }
        return status
    }

    static func mcpSources(_ automation: Automation) -> [LoopMCPSource] {
        automation.loop?.signals.compactMap { if case .mcp(let source) = $0 { source } else { nil } } ?? []
    }

    /// A signal for a Goal loop that starts cycles on signals (`LoopSpec.onSignal`): it queues an
    /// event like any trigger's, which starts a cycle when the loop's limits allow. Nothing for a
    /// loop that is off, paused or doesn't start on signals; the signal still waits in its inbox.
    /// Returns whether it queued one.
    @discardableResult
    public func signal(_ automation: Automation, title: String) throws -> Bool {
        try checkStorage()
        guard automation.enabled, !file.allPaused, automation.loop?.onSignal == true,
              file.records[automation.id.rawValue]?.pausedReason == nil else { return false }
        let now = clock().timeIntervalSince1970
        try update(automation.id) { record in
            record.pending.append(Pending(event: AutomationEvent(id: "signal:\(UUID().uuidString)", title: title, occurredAt: now), queuedAt: now))
            if record.pending.count > Self.pendingLimit { record.pending.removeFirst(record.pending.count - Self.pendingLimit) }
        }
        return true
    }

    /// Whether Project-owned automations fire: set once the Project execution adapter is
    /// installed. Until then their triggers are stored but paused.
    private var projectExecution = false

    public func enableProjectExecution(_ enabled: Bool) {
        projectExecution = enabled
    }

    public var allPaused: Bool { damage != nil || file.allPaused }

    public func setAllPaused(_ paused: Bool) throws {
        try checkStorage()
        guard file.allPaused != paused else { return }
        if paused {
            // A claim made before Pause All cannot become current just because Resume ran before
            // its destination captured the server's stop fence. Advance every active record's
            // authority now; reviewed claims made while paused keep this epoch until Stop.
            for id in file.records.keys {
                claimEpoch[id, default: 0] &+= 1
            }
        }
        file.allPaused = paused
        if !paused {
            let now = clock().timeIntervalSince1970
            for id in file.records.keys.map({ $0 }) {
                // One paused on its own stays so until its own Resume.
                if file.records[id]!.pausedReason == nil { Self.restartGitHub(&file.records[id]!, now: now) }
                Self.dropMissedSchedule(&file.records[id]!, now: now)
            }
            reads = [:]
        }
        save()
        host?.changed()
    }

    /// The current claim epoch: a launch compares its claim's authority against this at creation.
    func currentEpoch(for id: AutomationID) -> UInt64 { claimEpoch[id.rawValue, default: 0] }

    public func pause(_ id: AutomationID) throws {
        try update(id) { $0.pausedReason = "" }
        // Every explicit Pause/Stop invalidates claims made before it, including a reviewed Run
        // claimed while the automation was already paused. A fresh server stop fence alone would
        // otherwise authorize that claim after Stop finishes.
        claimEpoch[id.rawValue, default: 0] &+= 1
    }

    /// The process failed after dispatch returned. Don't pause an edited or
    /// removed automation for a stale attempt, or overwrite a person's pause.
    func startupFailed(_ automation: Automation) async {
        guard let host, await host.automations().contains(automation),
              let record = file.records[automation.id.rawValue], record.pausedReason == nil,
              record.fingerprint == Self.fingerprint(automation) else { return }
        let message = "Its thread failed to start. Check the failed run, then resume."
        do { try update(automation.id) { $0.pausedReason = message } } catch { return }
        await host.notify("\(automation.name) paused", message)
    }

    /// Resume after a pause or a lasting error: checks again on the next tick, and nothing that
    /// happened while paused fires (a new baseline).
    public func resume(_ id: AutomationID) throws {
        let now = clock().timeIntervalSince1970
        try update(id) {
            $0.pausedReason = nil
            $0.failures = 0
            $0.retryAt = nil
            $0.retryReason = nil
            $0.lastCheckedAt = nil
            $0.baselineAt = now
            Self.restartGitHub(&$0, now: now)
            Self.dropMissedSchedule(&$0, now: now)
            // A loop paused by failed readings reads again on the next tick.
            $0.watch?.failures = 0
            $0.watch?.nextReadingAt = nil
            // Its sources poll again on the next tick, and items from while it was paused still arrive.
            for key in $0.sources?.keys.map({ $0 }) ?? [] {
                $0.sources?[key]?.failures = 0
                $0.sources?[key]?.nextPollAt = nil
            }
        }
        reads = [:]
    }

    /// What happened on GitHub while paused doesn't fire: the cutoff moves to now, and the next check
    /// learns each head again rather than read a change as new commits.
    private static func restartGitHub(_ record: inout Record, now: Double) {
        // The fingerprint starts with the trigger's JSON.
        guard record.fingerprint.contains("\"type\":\"github\"") else { return }
        record.githubSince = now
        record.lastCheckedAt = nil
        record.heads = [:]
    }

    /// A time that came due while paused doesn't fire: the next tick counts from now.
    private static func dropMissedSchedule(_ record: inout Record, now: Double) {
        if let next = record.nextRunAt, next <= now { record.nextRunAt = nil }
    }

    public func dismiss(_ id: AutomationID, eventID: String) throws {
        try update(id) { $0.pending.removeAll { $0.event.id == eventID } }
    }

    /// Start one pending event's run now, past the daily and concurrent caps (the user asked).
    public func runPending(_ automation: Automation, eventID: String, scope: AutomationDeliveryScope? = nil) async throws {
        try checkStorage()
        // A start the host will refuse (run history unreadable) must not spend the event or a start.
        // Checked before reading the record: the actor may interleave a tick at this await.
        if let host, let held = await host.holdReason(automation) { throw SourceError(held, permanent: false) }
        if let scope {
            guard let validate = host?.validateDelivery, host?.reviewedStart != nil else {
                throw AgentStartFailure(message: "The host cannot verify this delivery.")
            }
            try await validate(scope)
        }
        guard let host, await host.automations().contains(automation),
              var record = file.records[automation.id.rawValue],
              let index = record.pending.firstIndex(where: { $0.event.id == eventID }) else {
            throw SourceError("That event is no longer pending.", permanent: true)
        }
        let pending = record.pending.remove(at: index)
        let now = clock().timeIntervalSince1970
        record.starts.append(now)
        if let key = pending.event.itemKey { record.windows[key] = Window(start: now) }
        // The claim's authority, captured in the claim's own turn: a Stop/Delete that
        // completes before the launch captures its stop fence must still refuse it.
        let authority = LaunchAuthority(epoch: claimEpoch[automation.id.rawValue, default: 0])
        try commitClaim(record, id: automation.id.rawValue)
        host.changed()
        do {
            if let scope {
                guard let start = host.reviewedStart else { throw AgentStartFailure(message: "The host cannot verify this delivery.") }
                try await start(automation, [pending.event], scope, authority)
            } else {
                try await host.start(automation, [pending.event], authority)
            }
        } catch {
            // Pause/Resume may have replaced the trigger state while this claimed
            // launch was outside the actor. Its refusal must not overwrite Resume.
            guard authority.epoch == claimEpoch[automation.id.rawValue, default: 0] else { throw error }
            // A delivery-guard rejection prevented any launch: restore the pending event
            // and do not record a spurious failed run.
            if scope != nil, (error as? AgentStartFailure)?.message == AutomationDeliveryReview.changed {
                if var current = file.records[automation.id.rawValue] {
                    if !current.pending.contains(where: { $0.event.id == pending.event.id }) {
                        current.pending.insert(pending, at: min(index, current.pending.count))
                    }
                    if let key = pending.event.itemKey { current.windows[key] = nil }
                    if let startIndex = current.starts.lastIndex(of: now) { current.starts.remove(at: startIndex) }
                    file.records[automation.id.rawValue] = current
                    save()
                    host.changed()
                }
                throw error
            }
            if !(error is RecordedAutomationFailure) {
                await host.recordFailure(automation.id, pending.event, "\(error)")
            }
            throw error
        }
    }

    /// Only publish a spent event once its removal is durable. On write failure
    /// both automatic dispatch and Run pending leave the event and budget intact.
    private func commitClaim(_ record: Record, id: String) throws {
        try checkStorage()
        var proposed = file
        proposed.records[id] = record
        do {
            try write(proposed)
        } catch {
            let reason = "Couldn’t save the trigger claim. The event is still pending; fix storage to resume."
            file.records[id]?.heldReason = reason
            host?.changed()
            throw SourceError(reason, permanent: false)
        }
        file = proposed
        lastGoodFile = proposed
    }

    /// The automation was removed: forget its cursors and queue.
    public func forget(_ id: AutomationID) {
        guard (try? checkStorage()) != nil, file.records.removeValue(forKey: id.rawValue) != nil else { return }
        claimEpoch.removeValue(forKey: id.rawValue)
        save()
        host?.changed()
    }

    private func update(_ id: AutomationID, _ change: (inout Record) -> Void) throws {
        try checkStorage()
        var record = file.records[id.rawValue] ?? Record()
        change(&record)
        file.records[id.rawValue] = record
        save()
        host?.changed()
    }

    // MARK: Ticking

    /// One pass over every triggered automation: rebaseline changed ones, fire due schedules,
    /// check GitHub where due, and start what the limits allow. A tick asked for while one runs
    /// waits for it, then runs.
    public func tick() async {
        let previous = currentTick
        let next = Task { [weak self] in
            await previous?.value
            await self?.runTick()
        }
        currentTick = next
        await next.value
    }

    private var currentTick: Task<Void, Never>?

    private func runTick() async {
        guard let host else { return }
        if let previousDamage = damage {
            var reset = false
            switch PersistedFile<File>.load(from: url) {
            case .loaded(let restored):
                file = restored
            case .missing:
                if let lastGoodFile {
                    do {
                        try write(lastGoodFile)
                    } catch {
                        ShepherdLog.error("Couldn't restore automation trigger state at \(url.path): \(error)")
                        damage = Damaged(description: "Couldn't restore the trigger state file: \(url.path)")
                        if damage != previousDamage { host.changed() }
                        return
                    }
                    file = lastGoodFile
                } else {
                    file = File()
                    reset = true
                }
            case .damaged(let original, let error):
                damage = Self.readDamage(at: url, original: original, error: error)
                if damage != previousDamage { host.changed() }
                return
            }
            lastGoodFile = file
            reads = [:]
            origins = [:]
            outbox = []
            damage = nil
            ShepherdLog.info("Automation trigger state recovered: \(url.path)")
            host.changed()
            if reset {
                await host.notify("Loop triggers file was reset; Pause all is off.", "Shepherd is using default trigger settings.")
            }
        } else if (try? checkStorage()) == nil {
            return
        }
        let before = file
        let automations = await host.automations()
        guard damage == nil else { return }
        let now = clock()
        calendar = currentCalendar()
        replan(in: calendar.timeZone, now: now.timeIntervalSince1970)
        reads = reads.filter { now.timeIntervalSince($0.value.at) < Self.pollInterval }
        let kept = Set(automations.map(\.id.rawValue))
        file.records = file.records.filter { kept.contains($0.key) }
        for automation in automations where automation.isTriggered {
            guard damage == nil else { return }
            if automation.projectID != nil && !projectExecution { continue }
            await advance(automation, now: now, host: host)
        }
        guard let stored = try? checkStorage() else { return }
        let day = Self.dayKey(now, calendar: calendar)
        let isNewDay = tickDay != nil && tickDay != day
        tickDay = day
        // Against the disk, not `before`: a save that failed, or a file deleted or replaced since, is put right too.
        if !sameFile(stored, file) { save() }
        // "N today" starts over at local midnight, though nothing in the file changed.
        if isNewDay || !sameFile(before, file) { host.changed() }
        let notes = outbox
        outbox = []
        await post(notes, host: host)
        await digestIfDue(automations, now: now)
    }

    /// Schedules keep the Mac's local time: in a new zone, runs still ahead are planned again. One
    /// already due fires first.
    private func replan(in zone: TimeZone, now: Double) {
        guard file.timeZone != zone.identifier else { return }
        if file.timeZone != nil {
            for id in file.records.keys.map({ $0 }) where file.records[id]?.nextRunAt.map({ $0 > now }) == true {
                file.records[id]?.nextRunAt = nil
            }
        }
        file.timeZone = zone.identifier
    }

    private func post(_ notes: [Note], host: Host) async {
        for note in notes {
            if let loop = note.loop, let loopHost {
                await loopHost.notify(loop.id, note.title, note.body, loop.kind)
            } else {
                await host.notify(note.title, note.body)
            }
        }
    }

    private func sameFile(_ a: File, _ b: File) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(a)) == (try? encoder.encode(b))
    }

    private func advance(_ automation: Automation, now: Date, host: Host) async {
        let id = automation.id.rawValue
        let time = now.timeIntervalSince1970
        var record = file.records[id] ?? Record()
        let fingerprint = Self.fingerprint(automation)
        if record.fingerprint != fingerprint {
            // New, edited or switched back on: only what happens from now on fires.
            record.fingerprint = fingerprint
            record.baselineAt = time
            record.lastCheckedAt = nil
            record.heads = [:]
            record.nextRunAt = nil
            record.failures = 0
            record.retryAt = nil
            record.retryReason = nil
            if automation.enabled, record.pausedReason?.isEmpty == false { record.pausedReason = nil }
        }
        record.seen = record.seen.filter { time - $0.value < Self.seenLifetime }
        record.pending.removeAll { time - $0.queuedAt > Self.pendingLifetime }
        record.starts.removeAll { time - $0 > 2 * 24 * 3600 }
        record.windows = record.windows.filter { $0.value.end.map { time - $0 < Self.seenLifetime } ?? true }
        file.records[id] = record
        guard automation.enabled, !file.allPaused, record.pausedReason == nil else { return }
        if let loop = automation.loop {
            await watch(automation, loop: loop, now: now, host: host)
            // Pause or Pause all may have landed while the metric was read: build on them.
            record = file.records[id] ?? record
            guard record.pausedReason == nil, !file.allPaused else { return }
        }

        switch automation.trigger {
        case .manual:
            // A Goal loop's own triggers (a slip, Continue) queue events like any other.
            guard automation.isGoalLoop else { return }
        case .schedule(var schedule):
            // One saved without a start counts from its baseline, not from each tick. It isn't written
            // back: that would change the fingerprint and rebaseline.
            schedule.start = schedule.start ?? record.baselineAt
            if let next = record.nextRunAt {
                if time >= next {
                    // Missed runs (the Mac slept, the app was closed) collapse into this one.
                    let title = "Scheduled run"
                    // So do ticks that could not start: only the latest one waits.
                    record.pending.removeAll { $0.event.id.hasPrefix("schedule:") }
                    record.pending.append(Pending(event: AutomationEvent(id: "schedule:\(Int(next))", title: title, occurredAt: next), queuedAt: time))
                    record.nextRunAt = schedule.next(after: now, calendar: calendar)?.timeIntervalSince1970
                }
            } else {
                record.nextRunAt = schedule.next(after: now, calendar: calendar)?.timeIntervalSince1970
            }
            record.lastCheckedAt = nil
        case .github(let triggers):
            if let retryAt = record.retryAt, retryAt > time { break }
            if let last = record.lastCheckedAt, time - last < Self.pollInterval { break }
            file.records[id] = record
            let since = max(record.baselineAt, record.githubSince ?? 0, time - Self.catchUpWindow,
                            (record.lastCheckedAt ?? 0) - Self.readOverlap)
            let fetched = await fetch(automation, triggers: triggers, since: Date(timeIntervalSince1970: since), now: now)
            // Pause, Resume or Dismiss may have landed while GitHub answered: build on them.
            record = file.records[id] ?? record
            guard record.pausedReason == nil, !file.allPaused else { return }
            apply(fetched, automation: automation, triggers: triggers, to: &record, now: now)
        }
        file.records[id] = record
        guard file.records[id]?.pausedReason == nil else { return }
        await dispatch(automation, host: host, now: now)
    }

    enum Fetched {
        /// `readAt` is when GitHub was asked, the oldest of the reads used: one may be another automation's.
        case items([GitHubItem], origin: String?, readAt: Date)
        case lasting(String)
        case passing(SourceError)
    }

    /// Reads every repository the triggers watch (each at most once a minute across automations,
    /// unless one needs it from further back).
    private func fetch(_ automation: Automation, triggers: [GitHubTrigger], since: Date, now: Date) async -> Fetched {
        var origin: String?
        if triggers.contains(where: { $0.repo == nil }) {
            let cwd = (automation.cwd as NSString).expandingTildeInPath
            if let cached = origins[cwd] { origin = cached } else {
                origin = await source.originRepo(cwd)
                origins[cwd] = origin
            }
            guard origin != nil else {
                origins[cwd] = nil
                return .lasting("\(automation.cwd) has no GitHub origin remote. Name the repository on the trigger.")
            }
        }
        var repos: [String] = []
        for trigger in triggers {
            if let repo = (trigger.repo ?? origin)?.lowercased(), !repos.contains(repo) { repos.append(repo) }
        }
        var items: [GitHubItem] = []
        var readAt = now
        for repo in repos {
            let result: Result<[GitHubItem], SourceError>
            var reused: (at: Date, since: Date, result: Result<[GitHubItem], SourceError>)?
            if let cached = reads[repo] {
                if case .failure = cached.result { reused = cached } else if cached.since <= since { reused = cached }
            }
            if let reused {
                result = reused.result
                readAt = min(readAt, reused.at)
            } else {
                do { result = .success(try await source.activity(repo, since)) } catch let error as SourceError {
                    result = .failure(error)
                } catch {
                    result = .failure(SourceError("\(error)", permanent: false))
                }
                reads[repo] = (now, since, result)
            }
            switch result {
            case .success(let read): items += read
            case .failure(let error): return error.permanent ? .lasting(error.description) : .passing(error)
            }
        }
        return .items(items, origin: origin, readAt: readAt)
    }

    private func apply(_ fetched: Fetched, automation: Automation, triggers: [GitHubTrigger], to record: inout Record, now: Date) {
        let time = now.timeIntervalSince1970
        let items: [GitHubItem], origin: String?, readAt: Date
        switch fetched {
        case .lasting(let reason):
            return pauseForError(&record, reason, automation: automation)
        case .passing(let error):
            record.failures += 1
            let backoff = min(Self.maxBackoff, Self.pollInterval * pow(2, Double(record.failures - 1)))
            record.retryAt = time + max(backoff, error.retryAfter ?? 0)
            record.retryReason = error.description
            return
        case .items(let read, let repo, let at):
            items = read
            origin = repo
            readAt = at
        }
        let since = max(record.baselineAt, record.githubSince ?? 0, time - Self.catchUpWindow)
        let previousCheck = record.lastCheckedAt ?? record.baselineAt
        let found = GitHubActivity.events(in: items, triggers: triggers, repoOf: { $0.repo ?? origin }, gate: automation.authorGate,
                                          since: Date(timeIntervalSince1970: since), now: now, heads: record.heads)
        for item in items where item.isPullRequest { if let head = item.headOID { record.heads[item.key] = head } }
        if record.heads.count > 400 { record.heads = Dictionary(uniqueKeysWithValues: record.heads.sorted { $0.key < $1.key }.suffix(400).map { ($0.key, $0.value) }) }
        for event in found where record.seen[event.id] == nil {
            record.seen[event.id] = time
            if let key = event.itemKey, let window = record.windows[key] {
                if event.kind == .pullRequestCommits {
                    // A push carries no time: the run's own is one seen across a span the run was in,
                    // whose head commit (when GitHub says) is no newer than the run.
                    let committed = items.first { $0.key == key }?.headCommittedAt?.timeIntervalSince1970
                    let end = window.end ?? .infinity
                    if window.start <= time, end >= previousCheck, committed.map({ $0 <= end }) ?? true { continue }
                } else if event.occurredAt >= window.start, event.occurredAt <= (window.end ?? .infinity) {
                    continue
                }
            }
            record.pending.append(Pending(event: event, queuedAt: time))
        }
        if record.pending.count > Self.pendingLimit { record.pending.removeFirst(record.pending.count - Self.pendingLimit) }
        record.failures = 0
        record.retryAt = nil
        record.retryReason = nil
        record.lastCheckedAt = readAt.timeIntervalSince1970
    }

    private func pauseForError(_ record: inout Record, _ reason: String, automation: Automation) {
        record.pausedReason = reason
        outbox.append(Note(title: "\(automation.name) paused", body: reason))
    }

    private func dispatch(_ automation: Automation, host: Host, now: Date) async {
        let id = automation.id.rawValue
        let time = now.timeIntervalSince1970
        let live = await host.liveRuns(automation.id)
        // Slow reads and starts can put this well after the tick began, and a run may push until now.
        let asked = clock().timeIntervalSince1970
        let held = await host.holdReason(automation)
        var threadState: ThreadState = .idle
        if case .thread(let agentID) = automation.destination { threadState = await host.threadState(agentID) }
        // Destination and model edits preserve polling cursors, but invalidate
        // the lookup just as they invalidate a claim.
        guard await host.automations().contains(automation), !file.allPaused,
              var record = file.records[id], record.pausedReason == nil,
              record.fingerprint == Self.fingerprint(automation) else { return }
        record.heldReason = held
        guard held == nil else {
            file.records[id] = record
            return
        }
        let liveItems = Set(live.compactMap { $0.flatMap(AutomationEvent.itemKey(ofEventID:)) })
        for (key, window) in record.windows where window.end == nil && !liveItems.contains(key) {
            record.windows[key]?.end = asked
        }
        // Activity on an item while this automation's run for it works never fires another.
        record.pending.removeAll { pending in
            guard let key = pending.event.itemKey, liveItems.contains(key), let window = record.windows[key] else { return false }
            return pending.event.occurredAt >= window.start
        }
        file.records[id] = record
        guard !record.pending.isEmpty else { return }
        var batch: [[Pending]] = []
        switch automation.destination {
        case .newThread:
            var running = live.count
            var today = runsToday(record, now: now)
            var busy = liveItems
            var waiting: [Pending] = []
            for next in record.pending {
                // One run per item at a time: a second event for it waits for the first run.
                let key = next.event.itemKey
                if (automation.limits.maxConcurrent == 0 || running < automation.limits.maxConcurrent),
                   automation.limits.maxPerDay == 0 || today < automation.limits.maxPerDay,
                   key.map({ !busy.contains($0) }) ?? true {
                    batch.append([next])
                    running += 1
                    today += 1
                    if let key { busy.insert(key) }
                } else {
                    waiting.append(next)
                }
            }
            record.pending = waiting
        case .thread:
            switch threadState {
            case .gone:
                pauseForError(&record, "Its thread was deleted. Choose a new destination, then resume.", automation: automation)
                file.records[id] = record
                return
            case .busy:
                break
            case .idle:
                let room = automation.limits.maxPerDay == 0 ? 20 : automation.limits.maxPerDay - runsToday(record, now: now)
                if room > 0 {
                    // Firings that piled up go as one message.
                    batch.append(Array(record.pending.prefix(min(room, 20))))
                    record.pending.removeFirst(batch[0].count)
                }
            }
        }
        if automation.limits.maxPerDay > 0, !record.pending.isEmpty,
           runsToday(record, now: now) + batch.count >= automation.limits.maxPerDay {
            let day = Self.dayKey(now, calendar: calendar)
            if record.capNotifiedDay != day {
                file.records[id]?.capNotifiedDay = day
                let count = record.pending.count
                outbox.append(Note(title: "\(automation.name) hit its daily limit",
                                   body: "\(count) event\(count == 1 ? "" : "s") waiting. They run tomorrow, or run one now from Loops."))
            }
        }
        // Claim one group at a time, before crossing into the host. The rest
        // remain pending across a pause, admission refusal or host restart.
        for (offset, candidates) in batch.enumerated() {
            // Subsequent groups re-check holdReason and concurrency/daily limits in case
            // an earlier start or concurrent manual action changed host state.
            if offset > 0 {
                if let laterHeld = await host.holdReason(automation) {
                    file.records[id]?.heldReason = laterHeld
                    return
                }
                let currentLive = await host.liveRuns(automation.id)
                guard let currentRecord = file.records[id] else { return }
                let liveCount = currentLive.count
                let todayCount = runsToday(currentRecord, now: now)
                if (automation.limits.maxConcurrent > 0 && liveCount >= automation.limits.maxConcurrent)
                    || (automation.limits.maxPerDay > 0 && todayCount >= automation.limits.maxPerDay) {
                    return
                }
            }
            // Configuration can change while the preceding group starts. Equality
            // includes picks and prompt, unlike the polling cursor fingerprint.
            guard await host.automations().contains(automation), var claim = file.records[id],
                  claim.fingerprint == Self.fingerprint(automation), claim.pausedReason == nil, !file.allPaused else { return }
            let group = candidates.filter { claim.pending.contains($0) }
            guard !group.isEmpty else { continue }
            claim.pending.removeAll { group.contains($0) }
            claim.starts.append(time)
            for pending in group { if let key = pending.event.itemKey { claim.windows[key] = Window(start: time) } }
            // The claim's authority, captured in the claim's own turn: a Stop/Delete that
            // completes before the launch captures its stop fence must still refuse it.
            let authority = LaunchAuthority(epoch: claimEpoch[id, default: 0])
            guard (try? commitClaim(claim, id: id)) != nil else { return }
            do {
                try await host.start(automation, group.map(\.event), authority)
            } catch {
                let message = "\(error)"
                let unchanged = await host.automations().contains(automation)
                // Resume owns the record once it advances the epoch. A refusal from
                // the older claimed launch must not pause it again or edit its state.
                guard authority.epoch == claimEpoch[id, default: 0] else { continue }
                guard var current = file.records[id] else { return }
                if !unchanged || error is AgentStartFailure || error is RecordedAutomationFailure {
                    // A launch refusal needs intervention. Don't retry the same
                    // opening, or burn the rest of the batch on the same bad pick.
                    for pending in group {
                        if let key = pending.event.itemKey { current.windows[key] = nil }
                    }
                    if unchanged && current.pausedReason == nil { pauseForError(&current, message, automation: automation) }
                    file.records[id] = current
                    if !(error is RecordedAutomationFailure) {
                        await host.recordFailure(automation.id, group.first?.event, message)
                    }
                    return
                }
                var exhausted: [AutomationEvent] = []
                for var pending in group {
                    pending.attempts += 1
                    if let key = pending.event.itemKey { current.windows[key] = nil }
                    if pending.attempts < Self.startAttempts {
                        current.pending.insert(pending, at: 0)
                    } else {
                        exhausted.append(pending.event)
                    }
                }
                file.records[id] = current
                for event in exhausted { await host.recordFailure(automation.id, event, message) }
            }
        }
    }

    // MARK: Goal loops

    /// Reads the loop's metric when due and starts the next cycle when one ended (`continues`).
    private func watch(_ automation: Automation, loop: LoopSpec, now: Date, host: Host) async {
        guard let loops = loopHost else { return }
        let id = automation.id.rawValue
        let time = now.timeIntervalSince1970
        guard var record = file.records[id] else { return }
        var watch = watched(record, automation)
        if let metric = loop.metric, metric.isHostRead,
           // A goal that is met and stops there needs no more readings.
           !(watch.goalState == .met && loop.afterDone == .stop),
           watch.nextReadingAt.map({ time >= $0 }) ?? true {
            // Read once, however late: missed readings aren't caught up.
            watch.nextReadingAt = time + Double(max(metric.intervalSeconds, LoopMetricSpec.minimumInterval))
            record.watch = watch
            file.records[id] = record
            let reading = await read(metric, automation: automation)
            // Removed while it read: nothing to record. Paused: recorded, but it starts nothing.
            guard let current = file.records[id] else { return }
            let entries = take(reading, automation: automation, metric: metric, before: nil,
                               fire: current.pausedReason == nil && !file.allPaused, notes: &outbox)
            await loops.record(automation.id, reading, entries)
            await host.loopReading(automation.id, reading)
        } else {
            record.watch = watch
            file.records[id] = record
        }
        await poll(automation, loop: loop, now: now, loops: loops)
        guard loop.continues else { return }
        let cycles = await loops.cycles(automation.id)
        guard var current = file.records[id], current.pausedReason == nil, !file.allPaused, var watch = current.watch,
              let last = cycles.last, let ended = last.endedAt, ended > max(watch.continuedAfter ?? 0, current.baselineAt) else { return }
        watch.continuedAfter = ended
        current.watch = watch
        file.records[id] = current
        // Nothing to do, stopped, failed or interrupted: a person looks before the next one.
        let done = last.reflection?.goalMet == true || (loop.doneCheck == .metric && watch.goalState == .met)
        guard last.phase == .done, !done else { return }
        let today = calendar.startOfDay(for: now).timeIntervalSince1970
        let started = cycles.filter { $0.startedAt >= today }.count
        if loop.budget.cyclesPerDay > 0, started >= loop.budget.cyclesPerDay {
            let day = Self.dayKey(now, calendar: calendar)
            guard current.capNotifiedDay != day else { return }
            current.capNotifiedDay = day
            file.records[id] = current
            outbox.append(Note(title: "\(automation.name) stopped continuing",
                               body: "It ran \(started) cycles today, its daily cap. Its triggers still start cycles.",
                               loop: (automation.id, .guardrail)))
            return
        }
        current.pending.append(Pending(event: AutomationEvent(id: "continue:\(last.id.uuidString)", title: "Continues after cycle \(last.number)",
                                                              occurredAt: ended), queuedAt: time))
        file.records[id] = current
    }

    /// Polls the loop's MCP sources that are due. A source's first poll only learns what is there;
    /// after it, each item it hasn't seen goes to the inbox, and with `onSignal` the batch queues one
    /// event (a cycle). Failures in a row pause the loop, as failed readings do; a configuration
    /// problem (no such server, a sign-in needed) pauses it at once.
    private func poll(_ automation: Automation, loop: LoopSpec, now: Date, loops: LoopHost) async {
        let id = automation.id.rawValue
        let time = now.timeIntervalSince1970
        let sources = Self.mcpSources(automation)
        if var record = file.records[id] {
            // A source removed or changed forgets its cursor.
            let keys = Set(sources.map(\.fingerprint))
            record.sources = record.sources?.filter { keys.contains($0.key) }
            if record.sources?.isEmpty == true { record.sources = nil }
            file.records[id] = record
        }
        for source in sources {
            let key = source.fingerprint
            guard var record = file.records[id], record.pausedReason == nil, !file.allPaused else { return }
            var cursor = record.sources?[key] ?? SourceCursor()
            guard cursor.nextPollAt.map({ time >= $0 }) ?? true else { continue }
            cursor.nextPollAt = time + Double(max(source.intervalSeconds, LoopMCPSource.minimumInterval))
            record.sources = (record.sources ?? [:]).merging([key: cursor]) { _, new in new }
            file.records[id] = record
            let since = Date(timeIntervalSince1970: (cursor.lastPolledAt ?? time) - LoopMCPSource.overlap)
            let found: Result<[LoopMCP.Item], LoopMCP.Failure>
            if let context = await loops.mcpContext(automation) {
                if let request = LoopMCP.Request(source.call, since: since) {
                    do throws(LoopMCP.Failure) {
                        let result = try await self.source.callMCP(request, context)
                        found = .success(try LoopMCP.items(in: result, path: source.items, id: source.id))
                    } catch {
                        found = .failure(error)
                    }
                } else {
                    found = .failure(LoopMCP.Failure("The \(source.call.tool) arguments aren't a JSON object.", permanent: true))
                }
            } else {
                found = .failure(LoopMCP.Failure("MCP servers are off in Settings ▸ Pi ▸ MCP servers.", permanent: true))
            }
            // Removed, paused or changed while the tool answered: build on what is there now.
            guard var current = file.records[id], var latest = current.sources?[key] else { return }
            switch found {
            case .failure(let failure):
                latest.failures += 1
                latest.problem = failure.description
                if (failure.permanent || latest.failures >= Self.readingFailureLimit), current.pausedReason == nil {
                    let reason = "Its \(source.call.server) source failed: \(failure.description) Fix it, then resume."
                    current.pausedReason = reason
                    outbox.append(Note(title: "\(automation.name) paused", body: reason, loop: (automation.id, .guardrail)))
                }
            case .success(let items):
                let first = latest.lastPolledAt == nil
                var fresh: [LoopMCP.Item] = []
                for item in items where latest.seen[item.id] == nil {
                    latest.seen[item.id] = time
                    fresh.append(item)
                }
                if latest.seen.count > Self.seenLimit {
                    latest.seen = Dictionary(uniqueKeysWithValues: latest.seen.sorted { ($0.value, $0.key) > ($1.value, $1.key) }
                        .prefix(Self.seenLimit).map { ($0.key, $0.value) })
                }
                latest.lastPolledAt = time
                latest.failures = 0
                latest.problem = nil
                if !first, !fresh.isEmpty {
                    for item in fresh.prefix(LoopMCP.itemLimit) {
                        // The first line says where it came from, so a step can answer it there.
                        await loops.signal(automation.id, "\(source.call.server) \(item.id)",
                                           "\(source.call.server) \(source.call.tool) item \(item.id):\n\(item.text)")
                    }
                    current = file.records[id] ?? current
                    if loop.onSignal, current.pausedReason == nil, !file.allPaused {
                        let count = fresh.count
                        current.pending.append(Pending(event: AutomationEvent(
                            id: "mcp:\(LoopMCPCall.normalized(source.call.server)):\(Int(time * 1000))",
                            title: "\(count) new from \(source.call.server) \(source.call.tool)", occurredAt: time), queuedAt: time))
                        if current.pending.count > Self.pendingLimit { current.pending.removeFirst(current.pending.count - Self.pendingLimit) }
                    }
                }
            }
            current.sources?[key] = latest
            file.records[id] = current
        }
    }

    /// The record's loop state, started over when the metric or folder changed.
    private func watched(_ record: Record, _ automation: Automation) -> LoopWatch {
        let fingerprint = Self.loopFingerprint(automation)
        if let watch = record.watch, watch.fingerprint == fingerprint { return watch }
        // Cycles that ended before now never continue.
        return LoopWatch(fingerprint: fingerprint, continuedAfter: clock().timeIntervalSince1970)
    }

    /// What a loop's reading state depends on: its metric and folder.
    static func loopFingerprint(_ automation: Automation) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let metric = (try? encoder.encode(automation.loop?.metric)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return [metric, automation.cwd].joined(separator: "|")
    }

    private func read(_ metric: LoopMetricSpec, automation: Automation) async -> LoopReading {
        do {
            let value: Double
            if case .mcp(let call, let path) = metric.source {
                value = try await readMCP(call, path: path, automation: automation)
            } else {
                value = try await source.readMetric(metric, automation.cwd)
            }
            return LoopReading(at: clock().timeIntervalSince1970, value: value)
        } catch {
            return LoopReading(at: clock().timeIntervalSince1970, failure: "\(error)")
        }
    }

    /// An MCP metric: the tool's answer at `path`, or its last number.
    private func readMCP(_ call: LoopMCPCall, path: String?, automation: Automation) async throws(LoopMCP.Failure) -> Double {
        guard let context = await loopHost?.mcpContext(automation) else { throw LoopMCP.Failure("MCP servers are off in Settings ▸ Pi ▸ MCP servers.") }
        guard let request = LoopMCP.Request(call, since: clock()) else { throw LoopMCP.Failure("The \(call.tool) arguments aren't a JSON object.") }
        return try LoopMCP.number(in: try await source.callMCP(request, context), path: path)
    }

    /// Applies a reading to the loop's state: failures in a row (the limit pauses the loop), the
    /// goal state and its banners, and the slip trigger when `fire`. A reading `before` a step is
    /// journaled, and one before Reflect becomes the baseline. Returns the journal entries it made.
    private func take(_ reading: LoopReading, automation: Automation, metric: LoopMetricSpec, before step: LoopStep?,
                      fire: Bool, notes: inout [Note]) -> [LoopJournalEntry] {
        let id = automation.id.rawValue
        var record = file.records[id] ?? Record()
        var watch = watched(record, automation)
        defer {
            record.watch = watch
            file.records[id] = record
        }
        guard let value = reading.value else {
            watch.failures += 1
            if watch.failures >= Self.readingFailureLimit, record.pausedReason == nil {
                let reason = "Its metric failed \(watch.failures) readings in a row: \(reading.failure ?? "no value"). Fix it, then resume."
                record.pausedReason = reason
                notes.append(Note(title: "\(automation.name) paused", body: reason, loop: (automation.id, .guardrail)))
            }
            return []
        }
        watch.failures = 0
        watch.last = reading
        if step == .reflect { watch.baseline = value }
        var entries: [LoopJournalEntry] = []
        if let step {
            entries.append(LoopJournalEntry(at: reading.at, kind: .reading, text: "\(metric.formatted(value)) before \(step.rawValue.capitalized)"))
        }
        let previous = watch.goalState
        let state = metric.goalState(value, baseline: watch.baseline)
        watch.goalState = state
        guard state != previous else { return entries }
        let words = "\(metric.formatted(value)), target \(metric.formatted(metric.target))"
        switch state {
        case .met:
            entries.append(LoopJournalEntry(at: reading.at, kind: .goalMet, text: "Goal met: \(words)"))
            notes.append(Note(title: "\(automation.name) met its goal", body: "Now \(words).", loop: (automation.id, .goalMet)))
        case .slipped:
            // The first reading starts the loop off short of its target: it slipped from nothing.
            if previous == nil {
                entries.append(LoopJournalEntry(at: reading.at, kind: .reading, text: "Started at \(words)"))
            } else {
                entries.append(LoopJournalEntry(at: reading.at, kind: .goalSlipped, text: "Slipped: \(words)"))
                notes.append(Note(title: "\(automation.name) slipped", body: "Now \(words).", loop: (automation.id, .goalSlipped)))
            }
            if fire, automation.loop?.onSlip == true {
                record.pending.append(Pending(event: AutomationEvent(id: "metric:\(Int(reading.at))", title: "Metric slipped: \(words)",
                                                                     occurredAt: reading.at), queuedAt: reading.at))
            }
        case .working:
            break
        }
        return entries
    }

    /// Reads a Goal loop's metric now and records it: right before Suggest and Reflect (`step`),
    /// or when a person asks. A reading under `freshReading` old is reused rather than read again.
    /// Nil when the loop has no metric the host reads. A slip found here starts no cycle: one is
    /// starting, or a person is looking.
    public func readNow(_ automation: Automation, before step: LoopStep? = nil) async throws -> LoopReading? {
        try checkStorage()
        guard let metric = automation.loop?.metric, metric.isHostRead, loopHost != nil else { return nil }
        let id = automation.id.rawValue
        if let record = file.records[id], let last = record.watch?.last, record.watch?.fingerprint == Self.loopFingerprint(automation),
           clock().timeIntervalSince1970 - last.at < Self.freshReading {
            if step == .reflect, let value = last.value {
                file.records[id]?.watch?.baseline = value
                save()
            }
            return last
        }
        let reading = await read(metric, automation: automation)
        try await store(reading, automation: automation, metric: metric, before: step)
        return reading
    }

    /// A value a step thread read (`loop_metric`): the agent source, which may come from the
    /// loop's MCP servers or the web. It counts like a reading the host took.
    public func recordReading(_ automation: Automation, value: Double, before step: LoopStep? = nil) async throws {
        guard let metric = automation.loop?.metric, value.isFinite else { return }
        try await store(LoopReading(at: clock().timeIntervalSince1970, value: value), automation: automation, metric: metric, before: step)
    }

    private func store(_ reading: LoopReading, automation: Automation, metric: LoopMetricSpec, before step: LoopStep?) async throws {
        try checkStorage()
        guard let host, let loopHost else { return }
        var notes: [Note] = []
        let entries = take(reading, automation: automation, metric: metric, before: step, fire: false, notes: &notes)
        save()
        host.changed()
        await loopHost.record(automation.id, reading, entries)
        await host.loopReading(automation.id, reading)
        await post(notes, host: host)
    }

    /// From `LoopDigest.hour` on, once a local day: builds the Goal loops' digest of the day since
    /// yesterday's, saves it and posts it, when something changed.
    private func digestIfDue(_ automations: [Automation], now: Date) async {
        guard let loopHost, damage == nil else { return }
        let goals = automations.filter(\.isGoalLoop)
        let day = LoopStore.day(now, calendar: calendar)
        guard !goals.isEmpty, calendar.component(.hour, from: now) >= LoopDigest.hour, file.digestDay != day,
              (try? checkStorage()) != nil else { return }
        file.digestDay = day
        save()
        let due = calendar.date(bySettingHour: LoopDigest.hour, minute: 0, second: 0, of: now) ?? now
        let since = (calendar.date(byAdding: .day, value: -1, to: due) ?? due).timeIntervalSince1970
        var loops: [LoopDigest.Loop] = []
        for automation in goals {
            // A day more of readings, for yesterday's value.
            let history = await loopHost.history(automation.id, since - 24 * 3600)
            loops.append(LoopDigest.Loop(automation: automation, history: history,
                                         goalState: file.records[automation.id.rawValue]?.watch?.goalState))
        }
        guard let digest = LoopDigest.build(day: day, at: now, since: since, loops: loops), let first = digest.items.first else { return }
        await loopHost.saveDigest(digest)
        await loopHost.notify(first.automationID, "Today's digest", digest.lines.joined(separator: "\n"), .digest)
    }

    private func runsToday(_ record: Record, now: Date) -> Int {
        let start = calendar.startOfDay(for: now).timeIntervalSince1970
        return record.starts.filter { $0 >= start }.count
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    /// What a run's cursors depend on: trigger, gate, directory (its origin), and the switch.
    static func fingerprint(_ automation: Automation) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let trigger = (try? encoder.encode(automation.trigger)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return [trigger, automation.authorGate.rawValue, automation.cwd, automation.enabled ? "on" : "off"].joined(separator: "|")
    }

    private static func readDamage(at url: URL, original: Data?, error: any Error) -> Damaged {
        ShepherdLog.error("Couldn't read automation trigger state at \(url.path): \(error)")
        return Damaged("trigger state", at: url, original: original, error: error)
    }

    private static func notifyDamage(to host: Host) async {
        await host.notify("Loop triggers paused", "Shepherd couldn't read the trigger state file. It will retry automatically.")
    }

    /// The actor owns the in-memory records. Check the disk before writing or firing in case
    /// the file became unreadable while the host was running or a tick was suspended.
    /// What the file holds now, empty when there is none. Throws when it can't be read.
    @discardableResult
    private func checkStorage() throws -> File {
        if let damage { throw damage }
        switch PersistedFile<File>.load(from: url) {
        case .loaded(let stored): return stored
        case .missing: return File()
        case .damaged(let original, let error):
            let problem = Self.readDamage(at: url, original: original, error: error)
            damage = problem
            outbox = []
            if let host {
                host.changed()
                Task { await Self.notifyDamage(to: host) }
            }
            throw problem
        }
    }

    /// Call only after checking storage, with no suspension between the check and this write.
    private func save() {
        lastGoodFile = file
        do {
            try write(file)
        } catch {
            ShepherdLog.warning("automation triggers not saved: \(error)")
        }
    }

    private func write(_ file: File) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(file).write(to: url, options: .atomic)
    }
}

extension AutomationTriggers.File {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeWhenPresent(Int.self, forKey: .version) ?? 1
        allPaused = try c.decodeWhenPresent(Bool.self, forKey: .allPaused) ?? false
        records = try c.decodeWhenPresent([String: AutomationTriggers.Record].self, forKey: .records) ?? [:]
        digestDay = try c.decodeWhenPresent(String.self, forKey: .digestDay)
        timeZone = try c.decodeWhenPresent(String.self, forKey: .timeZone)
    }
}

extension AutomationTriggers.LoopWatch {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try c.decodeWhenPresent(String.self, forKey: .fingerprint) ?? ""
        nextReadingAt = try c.decodeWhenPresent(Double.self, forKey: .nextReadingAt)
        failures = try c.decodeWhenPresent(Int.self, forKey: .failures) ?? 0
        goalState = try c.decodeWhenPresent(LoopGoalState.self, forKey: .goalState)
        last = try c.decodeWhenPresent(LoopReading.self, forKey: .last)
        baseline = try c.decodeWhenPresent(Double.self, forKey: .baseline)
        continuedAfter = try c.decodeWhenPresent(Double.self, forKey: .continuedAfter)
    }
}

extension LoopMetricSpec {
    /// The host reads it itself; an agent-read metric comes from a step thread.
    var isHostRead: Bool {
        if case .agent = source { return false }
        return true
    }
}

extension AutomationTriggers.Pending {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        event = try c.decode(AutomationEvent.self, forKey: .event)
        attempts = try c.decodeWhenPresent(Int.self, forKey: .attempts) ?? 0
        queuedAt = try c.decode(Double.self, forKey: .queuedAt)
    }
}

extension AutomationTriggers.Record {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        baselineAt = try c.decode(Double.self, forKey: .baselineAt)
        githubSince = try c.decodeWhenPresent(Double.self, forKey: .githubSince)
        lastCheckedAt = try c.decodeWhenPresent(Double.self, forKey: .lastCheckedAt)
        seen = try c.decode([String: Double].self, forKey: .seen)
        pending = try c.decode([AutomationTriggers.Pending].self, forKey: .pending)
        nextRunAt = try c.decodeWhenPresent(Double.self, forKey: .nextRunAt)
        pausedReason = try c.decodeWhenPresent(String.self, forKey: .pausedReason)
        failures = try c.decode(Int.self, forKey: .failures)
        retryAt = try c.decodeWhenPresent(Double.self, forKey: .retryAt)
        retryReason = try c.decodeWhenPresent(String.self, forKey: .retryReason)
        starts = try c.decode([Double].self, forKey: .starts)
        capNotifiedDay = try c.decodeWhenPresent(String.self, forKey: .capNotifiedDay)
        heads = try c.decodeWhenPresent([String: String].self, forKey: .heads) ?? [:]
        windows = try c.decodeWhenPresent([String: AutomationTriggers.Window].self, forKey: .windows) ?? [:]
        heldReason = try c.decodeWhenPresent(String.self, forKey: .heldReason)
        watch = try c.decodeWhenPresent(AutomationTriggers.LoopWatch.self, forKey: .watch)
        sources = try c.decodeWhenPresent([String: AutomationTriggers.SourceCursor].self, forKey: .sources)
    }
}

extension AutomationTriggers.SourceCursor {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seen = try c.decodeWhenPresent([String: Double].self, forKey: .seen) ?? [:]
        lastPolledAt = try c.decodeWhenPresent(Double.self, forKey: .lastPolledAt)
        nextPollAt = try c.decodeWhenPresent(Double.self, forKey: .nextPollAt)
        failures = try c.decodeWhenPresent(Int.self, forKey: .failures) ?? 0
        problem = try c.decodeWhenPresent(String.self, forKey: .problem)
    }
}

extension AutomationTriggers.Window {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decodeWhenPresent(Double.self, forKey: .end)
    }
}

private extension KeyedDecodingContainer {
    /// Older files may omit a field. A present null is not an omitted field.
    func decodeWhenPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        contains(key) ? try decode(type, forKey: key) : nil
    }
}

extension AutomationEvent {
    /// "owner/name#12" for a GitHub event, nil for a schedule tick.
    public var itemKey: String? { Self.itemKey(ofEventID: id) }

    public static func itemKey(ofEventID id: String) -> String? {
        guard !id.hasPrefix("schedule:"), let colon = id.firstIndex(of: ":") else { return nil }
        let key = String(id[..<colon])
        return key.contains("#") ? key : nil
    }
}

extension AutomationTriggers.Source {
    /// The user's `gh` (resolved by their login shell, or `ghPath`) and `git`.
    public static func gh(ghPath: String? = nil) -> Self {
        var source = Self(
            activity: { repo, since in
                try await GitHubActivity.read(repo: repo, since: since) { issues, pulls in
                    // The login shell's PATH first; Homebrew's usual places after it, for a user whose
                    // startup files don't add them.
                    let script = ghPath.map { "'\($0)' api graphql --input -" }
                        ?? #"PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" gh api graphql --input -"#
                    var environment = ProcessInfo.processInfo.environment
                    environment["GH_PROMPT_DISABLED"] = "1"
                    environment["NO_COLOR"] = "1"
                    let result: BoundedCommand.Result
                    do {
                        result = try await Task.detached {
                            try BoundedCommand.run(["/bin/zsh", "-l", "-c", script], environment: environment,
                                                   input: GitHubActivity.request(repo: repo, issues: issues, pulls: pulls),
                                                   timeout: 60, outputLimit: 8 << 20)
                        }.value
                    } catch {
                        throw AutomationTriggers.SourceError("gh didn't answer: \(error)", permanent: false)
                    }
                    let errors = String(decoding: result.errors, as: UTF8.self)
                    if result.status == 127 || errors.contains("command not found") {
                        throw AutomationTriggers.SourceError("gh isn't installed. Install the GitHub CLI, run gh auth login, then resume.", permanent: true)
                    }
                    if errors.contains("gh auth login") || errors.contains("HTTP 401") {
                        throw AutomationTriggers.SourceError("gh isn't signed in. Run gh auth login, then resume.", permanent: true)
                    }
                    if result.status != 0, result.output.isEmpty {
                        let rateLimited = errors.localizedCaseInsensitiveContains("rate limit")
                        throw AutomationTriggers.SourceError(
                            rateLimited ? "GitHub rate limit reached." : "GitHub check failed: \(errors.prefix(200))",
                            permanent: false, retryAfter: rateLimited ? 15 * 60 : nil)
                    }
                    do {
                        return try GitHubActivity.page(result.output, repo: repo)
                    } catch let error as GitHubActivity.ResponseError {
                        throw AutomationTriggers.SourceError(error.description, permanent: error.permanent)
                    }
                }
            },
            originRepo: { directory in
                let result = try? await Task.detached {
                    try BoundedCommand.run(["/usr/bin/git", "-C", directory, "remote", "get-url", "origin"], timeout: 10)
                }.value
                guard let result, result.status == 0 else { return nil }
                return GitHubActivity.repo(fromRemote: String(decoding: result.output, as: UTF8.self))
            }
        )
        source.readMetric = { metric, directory throws(AutomationTriggers.SourceError) in
            do { return try await LoopMetrics.read(metric, directory: directory, ghPath: ghPath) } catch {
                throw AutomationTriggers.SourceError("\(error)", permanent: false)
            }
        }
        return source
    }
}
