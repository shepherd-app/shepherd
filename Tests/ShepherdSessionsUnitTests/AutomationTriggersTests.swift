import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestKit
@testable import ShepherdSessions

/// The trigger engine against a stand-in GitHub and a stand-in app: what fires, what waits, what
/// never fires, and every bound reached (runs at once, runs a day, pending expiry, backoff, pause).
@Suite("Automation trigger engine")
struct AutomationTriggersTests {
    /// Everything the engine touches, recorded.
    final class World: @unchecked Sendable {
        let lock = NSLock()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        /// The Mac's zone, as the engine reads it.
        var zone = "UTC"
        var automations: [Automation] = []
        var items: [GitHubItem] = []
        var readError: AutomationTriggers.SourceError?
        var reads = 0
        /// The call of one check that fails (2 is its second page).
        var failingPage: Int?
        var started: [[AutomationEvent]] = []
        var live: [AutomationID: [String?]] = [:]
        /// Seconds that pass before the host says which runs are live.
        var liveDelay: TimeInterval = 0
        var thread: AutomationTriggers.ThreadState = .idle
        var refusal: String?
        var editDuringLookup = false
        var editOnStart = false
        var attempts = 0
        var failStarts = 0
        var failures: [String] = []
        var notes: [String] = []
        /// Times the engine said its status changed.
        var changed = 0
        var origin: String? = "acme/app"
        /// Why the host holds runs; a start then fails as the real host's does.
        var hold: String?
        // Goal loops: the metric's next value (or failure), and what the loop host was given.
        var metric: Result<Double, AutomationTriggers.SourceError> = .success(0)
        var metricReads = 0
        var readings: [LoopReading] = []
        var heard: [LoopReading] = []
        var journal: [LoopJournalEntry] = []
        var loopNotes: [String] = []
        var cycles: [LoopCycle] = []
        var digests: [LoopDigest] = []
        // MCP sources and metrics: what each tool answers next, the calls made, and the inbox.
        var mcp: [String: Result<Data, LoopMCP.Failure>] = [:]
        var mcpCalls: [LoopMCP.Request] = []
        var inbox: [(name: String, text: String)] = []

        func with<T>(_ body: (World) throws -> T) rethrows -> T { try lock.withLock { try body(self) } }
        func advance(_ seconds: TimeInterval) { with { $0.now = $0.now.addingTimeInterval(seconds) } }
    }

    static func engine(_ world: World, url: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("triggers-\(UUID().uuidString).json")) async -> AutomationTriggers {
        var source = AutomationTriggers.Source(
            activity: { repo, since in
                try await GitHubActivity.read(repo: repo, since: since) { issues, pulls in
                    try world.with { w in
                        w.reads += 1
                        if let error = w.readError { throw error }
                        if let failing = w.failingPage, issues == .after("\((failing - 1) * 20)") {
                            throw AutomationTriggers.SourceError("page \(failing) failed", permanent: false)
                        }
                        return Self.page(w.items, issues: issues, pulls: pulls)
                    }
                }
            },
            originRepo: { _ in world.with { $0.origin } })
        source.readMetric = { _, _ throws(AutomationTriggers.SourceError) in
            let next = world.with { w in
                w.metricReads += 1
                return w.metric
            }
            return try next.get()
        }
        source.callMCP = { request, _ throws(LoopMCP.Failure) in
            let next = world.with { w in
                w.mcpCalls.append(request)
                return w.mcp[request.tool] ?? .failure(LoopMCP.Failure("no such tool"))
            }
            return try next.get()
        }
        let engine = AutomationTriggers(url: url, source: source, clock: { world.with { $0.now } }, currentCalendar: {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: world.with { $0.zone })!
            return calendar
        })
        var host = AutomationTriggers.Host(
            automations: { world.with { $0.automations } },
            liveRuns: { id in
                world.with { w in
                    w.now += w.liveDelay
                    return w.live[id] ?? []
                }
            },
            threadState: { _ in world.with { w in
                if w.editDuringLookup { w.automations[0].destination = .newThread }
                return w.thread
            } },
            start: { automation, events, _ in
                try world.with { w in
                    if let hold = w.hold { throw AutomationTriggers.SourceError(hold, permanent: false) }
                    w.attempts += 1
                    if w.editOnStart {
                        w.automations[0].model = "codex:openai/new"
                        w.editOnStart = false
                    }
                    if let refusal = w.refusal { throw AgentStartFailure(message: refusal) }
                    if w.failStarts > 0 {
                        w.failStarts -= 1
                        throw AutomationTriggers.SourceError("worktree failed", permanent: false)
                    }
                    w.started.append(events)
                    w.live[automation.id, default: []].append(events.first?.id)
                }
            },
            recordFailure: { _, event, message in world.with { $0.failures.append("\(event?.id ?? "-"): \(message)") } },
            notify: { title, _ in world.with { $0.notes.append(title) } },
            holdReason: { _ in world.with { $0.hold } })
        host.changed = { world.with { $0.changed += 1 } }
        host.loopReading = { _, reading in world.with { $0.heard.append(reading) } }
        await engine.install(host)
        var loops = AutomationTriggers.LoopHost(
            record: { _, reading, entries in world.with { $0.readings.append(reading); $0.journal += entries } },
            cycles: { _ in world.with { $0.cycles } },
            history: { _, since in
                world.with { w in LoopHistory(journal: w.journal.filter { $0.at >= since }, readings: w.readings.filter { $0.at >= since }, cycles: w.cycles) }
            },
            saveDigest: { digest in world.with { $0.digests.append(digest) } },
            notify: { _, title, _, kind in world.with { $0.loopNotes.append("\(kind.rawValue): \(title)") } })
        loops.signal = { _, name, text in world.with { $0.inbox.append((name, text)) } }
        await engine.installLoops(loops)
        return engine
    }

    /// GitHub's answer: each connection newest first, 20 to a page, the cursor its offset.
    static func page(_ items: [GitHubItem], issues: GitHubActivity.Cursor, pulls: GitHubActivity.Cursor) -> GitHubActivity.Page {
        func slice(_ all: [GitHubItem], _ cursor: GitHubActivity.Cursor) -> ([GitHubItem], GitHubActivity.Connection) {
            let offset: Int
            switch cursor {
            case .top: offset = 0
            case .after(let text): offset = Int(text) ?? 0
            case .finished: return ([], .init())
            }
            let sorted = all.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            let found = Array(sorted.dropFirst(offset).prefix(20))
            return (found, .init(hasNextPage: offset + found.count < all.count, endCursor: "\(offset + found.count)",
                                 oldest: found.compactMap(\.updatedAt).min()))
        }
        let first = slice(items.filter { !$0.isPullRequest }, issues)
        let second = slice(items.filter(\.isPullRequest), pulls)
        return .init(items: first.0 + second.0, issues: first.1, pulls: second.1)
    }

    static func loop(_ limits: AutomationLimits = .default, gate: AutomationAuthorGate = .collaborators,
                     events: [GitHubEventKind] = [.issueLabeled], labels: [String] = ["shepherd"]) -> Automation {
        Automation(id: AutomationID(rawValue: "loop"), name: "issue loop", prompt: "speckit it", cwd: "/tmp",
                   trigger: .github([GitHubTrigger(events: events, labels: labels)]), authorGate: gate, limits: limits)
    }

    /// An issue labeled `label` by `actor` at `at`.
    static func labeled(_ number: Int, at: Date, label: String = "shepherd", author: String = "stranger",
                        association: String = "NONE", actor: String = "maintainer") -> GitHubItem {
        GitHubItem(repo: "acme/app", number: number, isPullRequest: false, title: "Issue \(number)", body: "please fix",
                   url: "https://github.com/acme/app/issues/\(number)", createdAt: at.addingTimeInterval(-3600),
                   author: author, association: association, labels: [label], headOID: nil, updatedAt: at,
                   events: [.init(id: "L\(number)-\(Int(at.timeIntervalSince1970))", at: at, activity: .labeled(label: label, actor: actor))])
    }

    // MARK: Persistence

    static func scratchTriggerFile() throws -> (root: URL, url: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, root.appendingPathComponent("automation-triggers.json"))
    }

    @Test(arguments: ["{", "", #"{"records":[]}"#, "null", #"{"allPaused":null}"#, #"{"version":1,"value":null}"#, "unreadable"])
    func damagedTriggerFileStopsDispatchAndStaysIntact(input: String) async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("missing-target")
        if input == "unreadable" {
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        } else {
            try Data(input.utf8).write(to: url)
        }
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        world.advance(61)
        world.with { $0.items = [Self.labeled(1, at: $0.now)] }
        await engine.tick()

        let status = await engine.status(of: automation)
        #expect(status.state == .paused && status.allPaused && status.storageDamaged == true)
        let reason = input == "unreadable" ? "Couldn't read the trigger state file" : "Invalid trigger state JSON"
        #expect(status.reason == "\(reason): \(url.path)")
        #expect(world.with { $0.reads == 0 && $0.started.isEmpty })
        #expect(world.with { $0.notes == ["Loop triggers paused"] })
        if input == "unreadable" {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == target.path)
            #expect(!FileManager.default.fileExists(atPath: target.path))
        } else {
            #expect(try Data(contentsOf: url) == Data(input.utf8))
        }
    }

    @Test(arguments: [false, true])
    func nextTickUsesRepairedDiskStateAndStartsDueWork(readFailure: Bool) async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.now = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let automation = Automation(id: AutomationID(rawValue: "brief"), name: "Brief", prompt: "brief me", cwd: "/tmp",
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")))
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        let healthy = try Data(contentsOf: url)
        // The restored copy is active, unlike the engine's last cached state.
        try await engine.setAllPaused(true)
        if readFailure {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: root.appendingPathComponent("not-readable"))
        } else {
            try Data("{".utf8).write(to: url)
        }
        world.advance(3600)
        await engine.tick()
        #expect(await engine.status(of: automation).storageDamaged == true)
        await #expect(throws: AutomationTriggers.Damaged.self) { try await engine.setAllPaused(false) }

        #expect(world.with { $0.started.isEmpty })
        try FileManager.default.removeItem(at: url)
        try healthy.write(to: url)
        await engine.tick()
        let recovered = await engine.status(of: automation)
        #expect(recovered.state == .active && !recovered.allPaused && recovered.storageDamaged != true)
        #expect(world.with { $0.started.map { $0.map(\.title) } } == [["Scheduled run"]])
    }

    @Test func removingRuntimeDamageRewritesTheLastGoodStateAndKeepsPauseAll() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("automation-triggers.json")
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        try await engine.setAllPaused(true)
        let healthy = try Data(contentsOf: url)
        try Data("{".utf8).write(to: url)
        world.advance(61)
        world.with { $0.items = [Self.labeled(1, at: $0.now)] }
        await engine.tick()
        #expect(await engine.status(of: automation).storageDamaged == true)

        try fm.removeItem(at: url)
        await engine.tick()
        let recovered = await engine.status(of: automation)
        #expect(recovered.storageDamaged != true && recovered.allPaused && recovered.state == .paused)
        #expect(try Data(contentsOf: url) == healthy)
        #expect(world.with { $0.started.isEmpty })
        // The label from while paused starts nothing; one from after the resume does.
        try await engine.setAllPaused(false)
        await engine.tick()
        #expect(world.with { $0.started.isEmpty })
        world.advance(61)
        world.with { $0.items.append(Self.labeled(2, at: $0.now.addingTimeInterval(-5))) }
        await engine.tick()
        #expect(world.with { $0.started.map { $0.map(\.number) } } == [[2]])
    }

    @Test func removingStartupDamageResetsPauseAllAndNotifiesOnce() async throws {
        let fm = FileManager.default
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? fm.removeItem(at: root) }
        try Data("{".utf8).write(to: url)
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        #expect(await engine.allPaused)
        try fm.removeItem(at: url)

        await engine.tick()
        let recovered = await engine.status(of: automation)
        #expect(recovered.storageDamaged != true && !recovered.allPaused && recovered.state == .active)
        world.advance(61)
        world.with { $0.items = [Self.labeled(1, at: $0.now)] }
        await engine.tick()
        #expect(world.with { $0.started.count == 1 })
        #expect(world.with { $0.notes } == ["Loop triggers paused", "Loop triggers file was reset; Pause all is off."])
    }

    @Test func damageReasonTracksTheLatestReadWithoutNotifyingAgain() async throws {
        let fm = FileManager.default
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? fm.removeItem(at: root) }
        try Data("{".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        #expect(await engine.status(of: automation).reason == "Permission denied reading the trigger state file: \(url.path)")

        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        await engine.tick()
        let damaged = await engine.status(of: automation)
        #expect(damaged.storageDamaged == true && damaged.state == .paused)
        #expect(damaged.reason == "Invalid trigger state JSON: \(url.path)")
        #expect(world.with { $0.notes } == ["Loop triggers paused"])
    }

    @Test(arguments: [false, true])
    func triggerFileReadsEitherShapeAndWritesOnlyLegacy(enveloped: Bool) async throws {
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = #"{"version":1,"allPaused":true,"records":{}}"#
        let input = enveloped ? #"{"version":1,"value":"# + legacy + "}" : legacy
        try Data(input.utf8).write(to: url)
        let engine = await Self.engine(world, url: url)

        #expect(await engine.status(of: automation).allPaused)
        try await engine.setAllPaused(false)
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(#"{"version":1,"allPaused":false,"records":{}}"#.utf8)) as? NSDictionary
        #expect(written == expected)
    }

    @Test func legacyTriggerFileKeepsPendingEventsAndDedupeCursors() throws {
        let json = """
        {"version":1,"records":{"loop":{
          "fingerprint":"acme-trigger","baselineAt":1000,"lastCheckedAt":1100,"seen":{"acme-event":1100},
          "pending":[{"event":{"id":"acme-event","title":"New issue","occurredAt":1100},"attempts":1,"queuedAt":1101}],
          "failures":0,"starts":[1050]}}}
        """
        let file = try JSONDecoder().decode(AutomationTriggers.File.self, from: Data(json.utf8))
        let record = try #require(file.records["loop"])
        #expect(!file.allPaused)
        #expect(record.fingerprint == "acme-trigger")
        #expect(record.lastCheckedAt == 1100)
        #expect(record.seen == ["acme-event": 1100])
        #expect(record.pending.map(\.event.id) == ["acme-event"])
        #expect(record.pending.map(\.attempts) == [1])
        #expect(record.starts == [1050])
        #expect(record.heads.isEmpty && record.windows.isEmpty)
    }

    @Test(arguments: [#"{"allPaused":true,"records":{}}"#, #"{"version":1,"allPaused":true}"#])
    func sparseTriggerFileKeepsGlobalPause(json: String) throws {
        let file = try JSONDecoder().decode(AutomationTriggers.File.self, from: Data(json.utf8))
        #expect(file.version == 1)
        #expect(file.allPaused)
        #expect(file.records.isEmpty)
    }

    @Test func legacyPendingEventStartsWithNoAttempts() throws {
        let json = #"{"event":{"id":"acme-event","title":"New issue","occurredAt":1100},"queuedAt":1101}"#
        let pending = try JSONDecoder().decode(AutomationTriggers.Pending.self, from: Data(json.utf8))
        #expect(pending.event.id == "acme-event")
        #expect(pending.queuedAt == 1101)
        #expect(pending.attempts == 0)
    }

    // MARK: GitHub matching

    @Test func parsesTheGraphQLAnswer() throws {
        let json = """
        {"data":{"repository":{
          "issues":{"pageInfo":{"hasNextPage":true,"endCursor":"next"},
            "nodes":[{"number":12,"title":"Fix login","body":"b","url":"u","createdAt":"2026-10-30T10:00:00Z","updatedAt":"2026-10-30T12:00:00Z",
            "authorAssociation":"NONE","author":{"login":"stranger"},"labels":{"nodes":[{"name":"shepherd"}]},
            "timelineItems":{"nodes":[
              {"__typename":"LabeledEvent","id":"LE1","createdAt":"2026-10-30T11:00:00Z","actor":{"login":"owner"},"label":{"name":"shepherd"}},
              {"__typename":"IssueComment","id":"IC1","createdAt":"2026-10-30T12:00:00Z","url":"cu","body":"hi","authorAssociation":"OWNER","author":{"login":"owner"}}]}}]},
          "pullRequests":{"nodes":[{"number":40,"title":"PR","body":"","url":"pu","createdAt":"2026-10-30T09:00:00Z",
            "authorAssociation":"MEMBER","author":{"login":"m"},"headRefOid":"abc","labels":{"nodes":[]},
            "commits":{"nodes":[{"commit":{"committedDate":"2026-10-30T09:30:00Z"}}]},
            "timelineItems":{"nodes":[
              {"__typename":"PullRequestReview","id":"R1","submittedAt":"2026-10-30T13:00:00Z","url":"ru","body":"lgtm","state":"APPROVED","authorAssociation":"MEMBER","author":{"login":"m2"}},
              {"__typename":"PullRequestReview","id":"R2","submittedAt":null,"state":"PENDING"},
              {"__typename":"MergedEvent","id":"M1","createdAt":"2026-10-30T14:00:00Z"}]}}]}}}}
        """
        let items = try GitHubActivity.parse(Data(json.utf8), repo: "acme/app")
        #expect(items.count == 2)
        #expect(items[0].key == "acme/app#12" && items[0].events.count == 2 && items[0].labels == ["shepherd"])
        #expect(items[1].isPullRequest && items[1].headOID == "abc" && items[1].events.count == 2)
        #expect(items[1].headCommittedAt == ISO8601DateFormatter().date(from: "2026-10-30T09:30:00Z"))
        #expect(items[0].headCommittedAt == nil)
        let page = try GitHubActivity.page(Data(json.utf8), repo: "acme/app")
        #expect(page.issues == .init(hasNextPage: true, endCursor: "next", oldest: Self.date("2026-10-30T12:00:00Z")))
        #expect(page.pulls == .init(), "no pageInfo is the last page")

        let missing = #"{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","message":"x"}]}"#
        #expect(throws: GitHubActivity.ResponseError(description: "Repository acme/app wasn't found, or gh can't see it.", permanent: true)) {
            try GitHubActivity.parse(Data(missing.utf8), repo: "acme/app")
        }
    }

    /// The author gate runs before anything reaches a model.
    @Test func authorGate() {
        let t = Date(timeIntervalSince1970: 1_000)
        func fire(_ item: GitHubItem, _ kinds: [GitHubEventKind], labels: [String] = []) -> [AutomationEvent] {
            GitHubActivity.events(in: [item], triggers: [GitHubTrigger(events: kinds, labels: labels)], repoOf: { _ in "acme/app" },
                                  gate: .collaborators, since: .distantPast, now: t, heads: [:])
        }
        // A maintainer labeling a stranger's issue fires: only triagers can label.
        #expect(fire(Self.labeled(1, at: t), [.issueLabeled], labels: ["shepherd"]).count == 1)
        // A stranger whose issue template applied the label doesn't.
        #expect(fire(Self.labeled(2, at: t, actor: "stranger"), [.issueLabeled]).isEmpty)
        // A stranger opening an issue doesn't; a member does.
        #expect(fire(Self.labeled(3, at: t), [.issueOpened]).isEmpty)
        #expect(fire(Self.labeled(4, at: t, association: "MEMBER"), [.issueOpened]).count == 1)
        // Comments are gated on the commenter.
        var commented = Self.labeled(5, at: t, association: "OWNER")
        commented.events = [.init(id: "C", at: t, activity: .comment(author: "x", association: "NONE", body: "do it", url: nil))]
        #expect(fire(commented, [.issueComment]).isEmpty)
        // A label other than the one asked for never fires.
        #expect(fire(Self.labeled(6, at: t, label: "bug"), [.issueLabeled], labels: ["shepherd"]).isEmpty)
    }

    @Test func newCommitsOnAPullRequest() {
        let t = Date(timeIntervalSince1970: 1_000)
        let pr = GitHubItem(repo: "acme/app", number: 9, isPullRequest: true, title: "PR", body: "", url: nil, createdAt: t,
                            author: "m", association: "MEMBER", labels: [], headOID: "new", events: [])
        let trigger = [GitHubTrigger(events: [.pullRequestCommits])]
        let first = GitHubActivity.events(in: [pr], triggers: trigger, repoOf: { _ in "acme/app" }, gate: .collaborators,
                                          since: .distantPast, now: t, heads: [:])
        #expect(first.isEmpty) // first sight is the baseline
        let pushed = GitHubActivity.events(in: [pr], triggers: trigger, repoOf: { _ in "acme/app" }, gate: .collaborators,
                                           since: .distantPast, now: t, heads: ["acme/app#9": "old"])
        #expect(pushed.map(\.id) == ["acme/app#9:commits:new"])
    }

    static func pushed(_ head: String, committedAt: Date? = nil) -> GitHubItem {
        GitHubItem(repo: "acme/app", number: 9, isPullRequest: true, title: "PR", body: "", url: nil,
                   createdAt: Date(timeIntervalSince1970: 0), author: "m", association: "MEMBER", labels: [], headOID: head,
                   headCommittedAt: committedAt, events: [])
    }

    /// A push carries no time, so one the run made just before it ended is seen only at a check after
    /// it. With no check for hours after the run (the Mac slept), a later push still fires.
    @Test(arguments: [false, true])
    func aRunsOwnLastPushStartsNothing(slept: Bool) async {
        let world = World()
        world.automations = [Self.loop(events: [.pullRequestCommits], labels: [])]
        world.items = [Self.pushed("a")]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [Self.pushed("b", committedAt: world.now)]
        await engine.tick()
        #expect(world.started.count == 1)

        if !slept { world.items = [Self.pushed("c", committedAt: world.now)] }
        world.live = [:]
        world.advance(15)
        await engine.tick()
        if !slept {
            world.advance(46)
            await engine.tick()
            #expect(world.started.count == 1)
            #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
        }

        world.advance(slept ? 5 * 3600 : 61)
        world.items = [Self.pushed("d", committedAt: world.now.addingTimeInterval(-5))]
        await engine.tick()
        #expect(world.started.map { $0.map(\.id) } == [["acme/app#9:commits:b"], ["acme/app#9:commits:d"]])
    }

    /// The tick that finds the run over began before the run's last push.
    @Test func aRunsPushDuringASlowTickStartsNothing() async {
        let world = World()
        world.automations = [Self.loop(events: [.pullRequestCommits], labels: [])]
        world.items = [Self.pushed("a")]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [Self.pushed("b", committedAt: world.now)]
        await engine.tick()
        #expect(world.started.count == 1)

        world.advance(15)
        world.items = [Self.pushed("c", committedAt: world.now.addingTimeInterval(10))]
        world.live = [:]
        world.liveDelay = 20
        await engine.tick()
        world.liveDelay = 0
        world.advance(61)
        await engine.tick()
        #expect(world.started.count == 1)
        #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
    }

    /// Two automations share one read a minute. The second, saved 45 s later, must not take the first
    /// one's older read for its own check, or its run's last push starts it again.
    @Test func aRunsOwnLastPushStartsNothingWhenAnotherAutomationReadTheRepository() async {
        let world = World()
        let first = Self.loop(events: [.issueOpened], labels: [])
        var second = Self.loop(events: [.pullRequestCommits], labels: [])
        second.id = AutomationID(rawValue: "second")
        world.automations = [first]
        world.items = [Self.pushed("a")]
        let engine = await Self.engine(world)
        let start = world.now
        for seconds in stride(from: 0, through: 300, by: 15) {
            world.now = start.addingTimeInterval(TimeInterval(seconds))
            switch seconds {
            case 45: world.automations = [first, second]
            // Someone's push starts the second's run.
            case 60: world.items = [Self.pushed("b", committedAt: start.addingTimeInterval(50))]
            // The run pushes just after the read at 120, and ends before the next one.
            case 135:
                world.items = [Self.pushed("c", committedAt: start.addingTimeInterval(123))]
                world.live = [:]
            default: break
            }
            await engine.tick()
        }
        #expect(world.started.map { $0.map(\.id) } == [["acme/app#9:commits:b"]])
        #expect(await engine.status(of: second).pending.isEmpty)
        #expect(world.reads == 6, "one read a minute for both")
    }

    static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    static func daily() -> Automation {
        Automation(id: AutomationID(rawValue: "brief"), name: "Brief", prompt: "brief me", cwd: "/tmp",
                   trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")))
    }

    @Test func aScheduleFollowsTheMacToANewZone() async {
        let world = World()
        world.zone = "America/New_York"
        world.now = Self.date("2026-12-07T01:00:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(await engine.status(of: automation).nextRunAt == Self.date("2026-12-07T14:00:00Z").timeIntervalSince1970)

        world.with { $0.zone = "Europe/London" }
        await engine.tick()
        let status = await engine.status(of: automation)
        #expect(status.nextRunAt == Self.date("2026-12-07T09:00:00Z").timeIntervalSince1970)
        #expect(status.timeZone == "Europe/London")
    }

    @Test func aRunDueWhenTheZoneChangesFiresOnce() async {
        let world = World()
        world.zone = "America/New_York"
        world.now = Self.date("2026-12-07T13:00:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()

        world.with { $0.now = Self.date("2026-12-07T15:00:00Z"); $0.zone = "Europe/London" }
        await engine.tick()
        await engine.tick()
        #expect(world.with { $0.started.count } == 1)
        #expect(await engine.status(of: automation).nextRunAt == Self.date("2026-12-08T09:00:00Z").timeIntervalSince1970)
    }

    @Test(arguments: [true, false])
    func aSavedNextRunIsReplannedOnlyWhenItsZoneIsKnown(savesZone: Bool) async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.zone = "America/New_York"
        world.now = Self.date("2026-12-07T01:00:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        await (await Self.engine(world, url: url)).tick()
        if !savesZone {
            var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            saved["timeZone"] = nil
            try JSONSerialization.data(withJSONObject: saved).write(to: url)
        }

        world.with { $0.zone = "Europe/London" }
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        let expected = Self.date(savesZone ? "2026-12-07T09:00:00Z" : "2026-12-07T14:00:00Z")
        #expect(await engine.status(of: automation).nextRunAt == expected.timeIntervalSince1970)
    }

    @Test(arguments: [1, 3])
    func aCountedScheduleWithNoStartEnds(count: Int) async {
        let world = World()
        world.now = Self.date("2026-12-07T08:00:00Z")
        let automation = Automation(id: AutomationID(rawValue: "brief"), name: "Brief", prompt: "brief me", cwd: "/tmp",
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;COUNT=\(count);BYHOUR=9;BYMINUTE=0")))
        world.automations = [automation]
        let engine = await Self.engine(world)
        for _ in 0..<6 {
            await engine.tick()
            world.live = [:]
            world.advance(24 * 3600)
        }
        #expect(world.started.count == count)
        #expect(await engine.status(of: automation).nextRunAt == nil)
    }

    @Test func aLateWakeKeepsAScheduleWithNoHourOnItsHour() async {
        let world = World()
        world.now = Self.date("2026-12-07T08:00:00Z")
        let automation = Automation(id: AutomationID(rawValue: "brief"), name: "Brief", prompt: "brief me", cwd: "/tmp",
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY")))
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        world.with { $0.now = Self.date("2026-12-08T11:30:00Z") }
        await engine.tick()
        #expect(await engine.status(of: automation).nextRunAt == Self.date("2026-12-09T08:00:00Z").timeIntervalSince1970)
    }

    @Test func aConnectionIsReadOnOnlyWhileItsPagesAreNewerThanTheCutoff() {
        let since = Date(timeIntervalSince1970: 100)
        let newer = GitHubActivity.Connection(hasNextPage: true, endCursor: "c", oldest: Date(timeIntervalSince1970: 101))
        var older = newer
        older.oldest = since
        var last = newer
        last.hasNextPage = false
        #expect(GitHubActivity.next(after: newer, since: since, read: 1) == .after("c"))
        #expect(GitHubActivity.next(after: older, since: since, read: 1) == .finished)
        #expect(GitHubActivity.next(after: last, since: since, read: 1) == .finished)
        #expect(GitHubActivity.next(after: newer, since: since, read: GitHubActivity.pageLimit) == .finished)
    }

    @Test func aFinishedConnectionIsNotAskedAgain() async throws {
        let asked = Locked<[[GitHubActivity.Cursor]]>([])
        let at = Date(timeIntervalSince1970: 200)
        let items = (10...39).map { Self.labeled($0, at: at) } + [Self.pushed("a")]
        let read = try await GitHubActivity.read(repo: "acme/app", since: Date(timeIntervalSince1970: 100)) { issues, pulls in
            asked.withValue { $0.append([issues, pulls]) }
            return Self.page(items, issues: issues, pulls: pulls)
        }
        #expect(read.count == 31)
        #expect(asked.current == [[.top, .top], [.after("20"), .finished]])
    }

    @Test func everyIssueLabeledBetweenTwoChecksStartsARunAndAQuietCheckMakesOneCall() async {
        let world = World()
        world.automations = [Self.loop(AutomationLimits(maxConcurrent: 0, maxPerDay: 0))]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = (1...30).map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        await engine.tick()
        #expect(world.started.count == 30)
        #expect(world.reads == 3, "two pages of issues")
        world.advance(3600)
        await engine.tick()
        world.advance(3600)
        world.with { $0.reads = 0 }
        await engine.tick()
        #expect(world.reads == 1)
    }

    @Test func aFailedSecondPageLeavesTheCheckToBeMadeAgain() async {
        let world = World()
        world.automations = [Self.loop(AutomationLimits(maxConcurrent: 0, maxPerDay: 0))]
        let engine = await Self.engine(world)
        await engine.tick()
        let checked = await engine.status(of: world.automations[0]).lastCheckedAt
        world.advance(61)
        world.items = (1...30).map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        world.failingPage = 2
        await engine.tick()
        #expect(world.started.isEmpty)
        #expect(await engine.status(of: world.automations[0]).lastCheckedAt == checked)
        world.failingPage = nil
        world.advance(61)
        await engine.tick()
        #expect(world.started.count == 30)
    }

    @Test func anAutomationNeedingMoreThanAnotherReadReadsAgain() async {
        let world = World()
        let older = Self.loop(AutomationLimits(maxConcurrent: 0, maxPerDay: 0))
        var newer = older
        newer.id = AutomationID(rawValue: "newer")
        world.automations = [older]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = (1...30).map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        // Enabled just now, so one page reaches back far enough for it, but not for the other.
        world.automations = [newer, older]
        await engine.tick()
        #expect(world.started.count == 30)
    }

    @Test func remoteURLs() {
        #expect(GitHubActivity.repo(fromRemote: "git@github.com:acme/app.git\n") == "acme/app")
        #expect(GitHubActivity.repo(fromRemote: "https://github.com/acme/app") == "acme/app")
        #expect(GitHubActivity.repo(fromRemote: "https://gitlab.com/acme/app.git") == nil)
    }

    // MARK: Engine

    /// What existed before the automation was enabled never fires; what happens after fires once.
    @Test func baselineAndDedupe() async {
        let world = World()
        world.automations = [Self.loop()]
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-60))]
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(world.started.isEmpty)
        world.advance(61)
        world.items.append(Self.labeled(2, at: world.now.addingTimeInterval(-5)))
        await engine.tick()
        #expect(world.started.map { $0.map(\.id) } == [["acme/app#2:labeled:L2-\(Int(world.now.addingTimeInterval(-5).timeIntervalSince1970))"]])
        world.advance(61)
        world.live = [:]
        await engine.tick()
        #expect(world.started.count == 1)
        // GitHub is read at most once a minute.
        let reads = world.reads
        world.advance(10)
        await engine.tick()
        #expect(world.reads == reads)
    }

    /// Runs at once and runs a day are both hard limits; past them events wait, and one note says so.
    @Test func limits() async {
        let world = World()
        world.automations = [Self.loop(AutomationLimits(maxConcurrent: 2, maxPerDay: 3))]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = (1...5).map { Self.labeled($0, at: world.now.addingTimeInterval(-Double(10 - $0))) }
        await engine.tick()
        #expect(world.started.count == 2)
        var status = await engine.status(of: world.automations[0])
        #expect(status.pending.count == 3 && status.runsToday == 2)
        // Runs finish: one more fits under the daily limit of 3, then the rest wait.
        world.live = [:]
        world.advance(61)
        await engine.tick()
        #expect(world.started.count == 3)
        world.live = [:]
        world.advance(61)
        await engine.tick()
        #expect(world.started.count == 3)
        status = await engine.status(of: world.automations[0])
        #expect(status.pending.count == 2)
        #expect(world.notes.filter { $0.contains("daily limit") }.count == 1)
        // The user can run one now past the limit.
        await #expect(throws: Never.self) { try await engine.runPending(world.automations[0], eventID: status.pending[0].id) }
        #expect(world.started.count == 4)
        // Pending events expire after a week.
        world.advance(AutomationTriggers.pendingLifetime + 1)
        world.readError = AutomationTriggers.SourceError("offline", permanent: false)
        await engine.tick()
        #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
    }

    /// Run now on a queued event while the host can't start (unreadable run history): the event stays
    /// queued and no start is charged, so it runs once the hold lifts.
    @Test func runningAnEventTheHostWillRefuseKeepsItRunnable() async throws {
        let world = World()
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-5))]
        world.hold = "Invalid run history JSON"
        await engine.tick()
        let before = await engine.status(of: world.automations[0])
        #expect(before.pending.count == 1)
        await #expect(throws: AutomationTriggers.SourceError.self) {
            try await engine.runPending(world.automations[0], eventID: before.pending[0].id)
        }
        let after = await engine.status(of: world.automations[0])
        #expect(after.pending == before.pending && after.runsToday == before.runsToday)
        #expect(world.failures.isEmpty)
        world.hold = nil
        try await engine.runPending(world.automations[0], eventID: before.pending[0].id)
        #expect(world.started.count == 1)
    }

    @Test(arguments: [0, 13]) func unlimitedConcurrencyStillHonorsTheDailyLimit(maxPerDay: Int) async {
        let world = World()
        world.automations = [Self.loop(AutomationLimits(maxConcurrent: 0, maxPerDay: maxPerDay))]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = (1...12).map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        await engine.tick()
        #expect(world.started.count == 12)
        #expect(world.live[world.automations[0].id]?.count == 12)
        #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
        // Existing live runs impose no cap, but the independent daily bound still does.
        world.advance(61)
        world.items += (13...15).map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        await engine.tick()
        let expected = maxPerDay == 0 ? 15 : 13
        #expect(world.started.count == expected)
        let status = await engine.status(of: world.automations[0])
        #expect(status.pending.count == 15 - expected && status.runsToday == expected)
        #expect(world.notes.filter { $0.contains("daily limit") }.count == (maxPerDay == 0 ? 0 : 1))
        world.live = [:]
        world.advance(61)
        await engine.tick()
        #expect(world.started.count == expected)
        world.advance(86_400)
        await engine.tick()
        #expect(world.started.count == 15)
    }

    @Test(arguments: [false, true])
    func noDailyLimitKeepsConcurrencyAndThreadBatchBounds(existingThread: Bool) async {
        let world = World()
        var automation = Self.loop(AutomationLimits(maxConcurrent: 2, maxPerDay: 0))
        if existingThread { automation.destination = .thread(AgentID(rawValue: "t")) }
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        // More than the largest finite daily cap, all in the same day.
        for batch in 0..<21 {
            world.advance(61)
            world.items = (1...10).map { Self.labeled(batch * 10 + $0, at: world.now.addingTimeInterval(-1)) }
            if existingThread { world.thread = .busy }
            await engine.tick()
            if existingThread {
                #expect(await engine.status(of: automation).pending.count == 10)
                world.thread = .idle
            } else {
                #expect(world.live[automation.id]?.count == 2)
            }
            for _ in 0..<5 {
                world.live = [:]
                await engine.tick()
                if await engine.status(of: automation).pending.isEmpty { break }
            }
            #expect(await engine.status(of: automation).pending.isEmpty)
            world.live = [:]
        }
        #expect(world.started.flatMap { $0 }.count == 210)
        #expect(world.started.allSatisfy { $0.count <= (existingThread ? 20 : 1) })
        #expect(world.notes.isEmpty)
    }

    /// A lasting error pauses with its reason and one note; a passing one backs off and retries.
    @Test func failures() async throws {
        let world = World()
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        world.readError = AutomationTriggers.SourceError("offline", permanent: false)
        await engine.tick()
        var status = await engine.status(of: world.automations[0])
        #expect(status.state == .retrying && status.retryAt == world.now.timeIntervalSince1970 + 60)
        world.advance(61)
        await engine.tick()
        status = await engine.status(of: world.automations[0])
        #expect(status.retryAt == world.now.timeIntervalSince1970 + 120)
        // Backoff tops out at 30 minutes.
        for _ in 0..<10 { world.advance(AutomationTriggers.maxBackoff); await engine.tick() }
        status = await engine.status(of: world.automations[0])
        #expect(status.retryAt.map { $0 - world.now.timeIntervalSince1970 } == AutomationTriggers.maxBackoff)
        world.readError = AutomationTriggers.SourceError("gh isn't signed in.", permanent: true)
        world.advance(AutomationTriggers.maxBackoff)
        await engine.tick()
        status = await engine.status(of: world.automations[0])
        #expect(status.state == .paused && status.reason == "gh isn't signed in.")
        let reads = world.reads
        world.advance(3600)
        await engine.tick()
        #expect(world.reads == reads) // paused means no checks
        #expect(world.notes == ["issue loop paused"])
        // Resume checks again and fires nothing from while it was paused.
        world.readError = nil
        world.items = [Self.labeled(7, at: world.now.addingTimeInterval(-30))]
        try await engine.resume(world.automations[0].id)
        await engine.tick()
        #expect(world.reads == reads + 1 && world.started.isEmpty)
    }

    /// No GitHub origin and no repository named: pause, saying how to fix it.
    @Test func missingOrigin() async {
        let world = World()
        world.origin = nil
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        await engine.tick()
        let status = await engine.status(of: world.automations[0])
        #expect(status.state == .paused && status.reason?.contains("no GitHub origin") == true)
    }

    /// Activity on an item while this automation's own run for it works (its comments, pushes)
    /// never fires another run for it.
    @Test func ownRunDoesNotRetrigger() async {
        let world = World()
        world.automations = [Self.loop(events: [.issueLabeled, .issueComment], labels: [])]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        var item = Self.labeled(1, at: world.now.addingTimeInterval(-5), association: "OWNER")
        world.items = [item]
        await engine.tick()
        #expect(world.started.count == 1)
        world.advance(61)
        item.events.append(.init(id: "C1", at: world.now.addingTimeInterval(-5),
                                 activity: .comment(author: "owner", association: "OWNER", body: "PR opened", url: nil)))
        world.items = [item]
        await engine.tick()
        #expect(world.started.count == 1)
        // After the run ends, a new comment fires again.
        world.live = [:]
        world.advance(61)
        await engine.tick()
        world.advance(61)
        item.events.append(.init(id: "C2", at: world.now.addingTimeInterval(-5),
                                 activity: .comment(author: "owner", association: "OWNER", body: "one more thing", url: nil)))
        world.items = [item]
        await engine.tick()
        #expect(world.started.count == 2)
    }

    /// A run that can't start is retried once, then recorded as a failed run.
    @Test func scheduledBootFailureSurvivesRestartAndIgnoresStaleAttempts() async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.now = Self.date("2026-12-07T08:59:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        world.advance(60)
        await engine.tick()
        var stale = automation
        stale.model = "retired:acme/old"
        await engine.startupFailed(stale)
        #expect(await engine.status(of: automation).state == .active)
        await engine.startupFailed(automation)
        let restarted = await Self.engine(world, url: url)
        world.advance(86400)
        await restarted.tick()
        #expect(await restarted.status(of: automation).state == .paused)
        #expect(world.started.count == 1)
    }

    @Test(arguments: [false, true])
    func editingDuringStartFencesTheRestOfTheBatch(refused: Bool) async {
        let world = World()
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [1, 2].map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        world.editOnStart = true
        if refused { world.refusal = "Old pick no longer available" }
        await engine.tick()
        let status = await engine.status(of: world.automations[0])
        #expect(world.attempts == 1 && status.pending.count == 1)
        #expect(status.state == .active && status.reason == nil)
        #expect(world.failures.count == (refused ? 1 : 0))
        world.refusal = nil
        world.advance(61)
        await engine.tick()
        #expect(world.attempts == 2)
    }

    @Test func admissionRefusalPausesWithoutRetry() async {
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [1, 2].map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        world.refusal = "Enable the pinned harness"
        await engine.tick()
        world.advance(600)
        await engine.tick()
        let status = await engine.status(of: automation)
        #expect(status.state == .paused && status.reason == world.refusal)
        #expect(world.attempts == 1 && world.failures.count == 1)
        #expect(status.pending.count == 1)
    }

    @Test func startFailures() async {
        let world = World()
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-5))]
        world.failStarts = 2
        await engine.tick()
        #expect(world.started.isEmpty && world.failures.isEmpty)
        world.advance(61)
        await engine.tick()
        #expect(world.started.isEmpty && world.failures.count == 1)
        #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
    }

    /// A missed schedule (the Mac slept for hours) runs once, then keeps its rhythm.
    @Test func scheduleCatchesUpOnce() async {
        let world = World()
        world.now = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        world.automations = [Automation(id: AutomationID(rawValue: "s"), name: "brief", prompt: "brief me", cwd: "/tmp",
                                        trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")))]
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(await engine.status(of: world.automations[0]).nextRunAt == world.now.timeIntervalSince1970 + 3600)
        world.advance(5 * 3600 + 120)
        await engine.tick()
        #expect(world.started.count == 1 && world.started[0][0].kind == nil)
        let next = await engine.status(of: world.automations[0]).nextRunAt
        #expect(next == ISO8601DateFormatter().date(from: "2026-10-30T14:00:00Z")!.timeIntervalSince1970)
    }

    /// Every save replaces the file, so a new file number is a save even when the bytes match.
    static func fileNumber(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    @Test func aScheduleBetweenRunsSavesAndPushesNothing() async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.now = Self.date("2026-12-07T08:00:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        await (await Self.engine(world, url: url)).tick()
        // An older build saved the time of its last tick.
        var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var records = try #require(saved["records"] as? [String: [String: Any]])
        records["brief"]?["lastCheckedAt"] = world.now.timeIntervalSince1970
        saved["records"] = records
        try JSONSerialization.data(withJSONObject: saved).write(to: url)

        let engine = await Self.engine(world, url: url)
        world.advance(15)
        await engine.tick()
        #expect(await engine.status(of: automation).lastCheckedAt == nil)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("lastCheckedAt"))

        let settled = try Data(contentsOf: url)
        let pushes = world.with { $0.changed }
        var number = try Self.fileNumber(url), saves = 0
        for _ in 0..<20 {
            world.advance(15)
            await engine.tick()
            let current = try Self.fileNumber(url)
            if current != number { saves += 1 }
            number = current
        }
        let pushed = world.with { $0.changed } - pushes
        #expect(pushed == 0)
        #expect(saves == 0)
        #expect(try Data(contentsOf: url) == settled)

        world.with { $0.now = Self.date("2026-12-07T09:00:00Z") }
        await engine.tick()
        #expect(world.with { $0.started.count } == 1)
        #expect(world.with { $0.changed } - pushes == pushed + 1)
        #expect(try Self.fileNumber(url) != number)
        let status = await engine.status(of: automation)
        #expect(status.nextRunAt == Self.date("2026-12-08T09:00:00Z").timeIntervalSince1970 && status.runsToday == 1)
    }

    @Test func failedClaimWaitsForDurableStorageBeforeDispatch() async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let world = World()
        world.now = Self.date("2026-12-07T08:59:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        world.advance(60)
        await engine.tick()
        await engine.tick()
        #expect(world.with { $0.attempts } == 0)
        let held = await engine.status(of: automation)
        #expect(held.state == .paused && held.pending.count == 1 && held.runsToday == 0)
        let event = try #require(held.pending.first)
        await #expect(throws: AutomationTriggers.SourceError.self) {
            try await engine.runPending(automation, eventID: event.id)
        }
        #expect(world.attempts == 0)
        #expect(await engine.status(of: automation).pending == [event])
        let stale = await Self.engine(world, url: url)
        #expect(await stale.status(of: automation).nextRunAt == Self.date("2026-12-07T09:00:00Z").timeIntervalSince1970)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        world.advance(15)
        await engine.tick()
        #expect(world.started == [[event]])
        let restarted = await Self.engine(world, url: url)
        await restarted.tick()
        #expect(world.with { $0.started.count } == 1)
        #expect(await restarted.status(of: automation).nextRunAt == Self.date("2026-12-08T09:00:00Z").timeIntervalSince1970)
    }

    /// The file is only written on a change, so losing it between runs would lose every pause and next run at a restart.
    @Test(arguments: [false, true]) func aStateFileDeletedOrReplacedBetweenRunsIsPutRightOnTheNextTick(replaced: Bool) async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.now = Self.date("2026-12-07T08:59:00Z")
        world.automations = [Self.daily()]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        let beforeRun = try Data(contentsOf: url)
        world.advance(60)
        await engine.tick()
        world.live = [:]
        world.advance(15)
        await engine.tick()
        let settled = try Data(contentsOf: url), pushes = world.with { $0.changed }
        #expect(settled != beforeRun)

        if replaced { try beforeRun.write(to: url) } else { try FileManager.default.removeItem(at: url) }
        world.advance(15)
        await engine.tick()
        #expect(try Data(contentsOf: url) == settled)
        #expect(world.with { $0.changed } == pushes)
        #expect(world.with { $0.started.count } == 1)
    }

    @Test func localMidnightPushesOnceWithoutSaving() async throws {
        let (root, url) = try Self.scratchTriggerFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = World()
        world.zone = "America/New_York"
        world.now = Self.date("2026-12-07T13:59:00Z")
        let automation = Self.daily()
        world.automations = [automation]
        let engine = await Self.engine(world, url: url)
        await engine.tick()
        world.advance(60)
        await engine.tick()
        world.live = [:]
        #expect(await engine.status(of: automation).runsToday == 1)
        let number = try Self.fileNumber(url), pushes = world.with { $0.changed }

        // Midnight in UTC is still the same day here.
        for time in ["2026-12-07T23:59:50Z", "2026-12-08T00:00:05Z", "2026-12-08T04:59:50Z"] {
            world.with { $0.now = Self.date(time) }
            await engine.tick()
        }
        #expect(world.with { $0.changed } == pushes)
        for _ in 0..<3 {
            world.advance(15)
            await engine.tick()
        }
        #expect(world.with { $0.changed } == pushes + 1)
        #expect(try Self.fileNumber(url) == number)
        #expect(await engine.status(of: automation).runsToday == 0)
    }

    @Test func aGitHubTriggerStillRecordsItsCheck() async {
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world)
        for _ in 0..<2 {
            await engine.tick()
            #expect(await engine.status(of: automation).lastCheckedAt == world.with { $0.now.timeIntervalSince1970 })
            world.advance(61)
        }
    }

    /// A schedule time that passed while paused doesn't fire on Resume or on Pause all turned off;
    /// one still ahead stays.
    @Test(arguments: [false, true]) func resumingDropsTheScheduledRunMissedWhilePaused(pauseAll: Bool) async throws {
        let world = World()
        world.now = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let id = AutomationID(rawValue: "s")
        world.automations = [Automation(id: id, name: "brief", prompt: "brief me", cwd: "/tmp",
                                        trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")))]
        let engine = await Self.engine(world)
        func pause(_ paused: Bool) async throws {
            if pauseAll { try await engine.setAllPaused(paused) } else if paused { try await engine.pause(id) } else { try await engine.resume(id) }
        }
        await engine.tick()
        let first = world.now.timeIntervalSince1970 + 3600
        try await pause(true)
        world.advance(60)
        try await pause(false)
        #expect(await engine.status(of: world.automations[0]).nextRunAt == first, "a run still ahead stays")
        try await pause(true)
        world.advance(3 * 3600)
        await engine.tick()
        try await pause(false)
        await engine.tick()
        #expect(world.started.isEmpty)
        let next = ISO8601DateFormatter().date(from: "2026-10-30T12:00:00Z")!.timeIntervalSince1970
        #expect(await engine.status(of: world.automations[0]).nextRunAt == next)
    }

    /// What happened on GitHub while paused never fires; what was already waiting still runs.
    @Test(arguments: [false, true]) func resumingStartsNothingForWhatGitHubDidWhilePaused(pauseAll: Bool) async throws {
        let world = World()
        let automation = Self.loop(AutomationLimits(maxConcurrent: 0, maxPerDay: 0), events: [.issueLabeled, .pullRequestCommits], labels: [])
        let id = automation.id
        world.automations = [automation]
        world.items = [Self.pushed("a")]
        let engine = await Self.engine(world)
        func pause(_ paused: Bool) async throws {
            if pauseAll { try await engine.setAllPaused(paused) } else if paused { try await engine.pause(id) } else { try await engine.resume(id) }
        }
        await engine.tick()
        world.advance(61)
        world.hold = "held"
        world.items = [Self.pushed("a"), Self.labeled(1, at: world.now)]
        await engine.tick()
        try await pause(true)
        world.advance(61)
        world.items = [Self.pushed("b"), Self.labeled(2, at: world.now)]
        await engine.tick()
        world.advance(61)
        try await pause(false)
        world.hold = nil
        await engine.tick()
        #expect(world.started.map { $0.map(\.number) } == [[1]])

        world.advance(61)
        world.items = [Self.pushed("c"), Self.labeled(3, at: world.now.addingTimeInterval(-5))]
        await engine.tick()
        #expect(world.started.map { $0.map(\.number) } == [[1], [3], [9]])
    }

    /// Ticks that find every slot taken leave one scheduled run waiting, not one each.
    @Test func blockedScheduleTicksRunOnce() async {
        let world = World()
        world.now = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let id = AutomationID(rawValue: "s")
        world.automations = [Automation(id: id, name: "brief", prompt: "brief me", cwd: "/tmp",
                                        trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")))]
        let engine = await Self.engine(world)
        await engine.tick()
        world.live[id] = ["a", "b"]
        for _ in 0..<5 {
            world.advance(3600)
            await engine.tick()
        }
        let waiting = await engine.status(of: world.automations[0]).pending
        #expect(world.started.isEmpty && waiting.map(\.id) == ["schedule:\(Int(world.now.timeIntervalSince1970))"])
        world.live = [:]
        await engine.tick()
        #expect(world.started.count == 1)
        #expect(await engine.status(of: world.automations[0]).pending.isEmpty)
    }

    /// A thread destination gets every waiting firing in one message, waits while the thread
    /// works, and pauses when the thread is gone.
    @Test func staleGoneCannotPauseReplacement() async {
        let world = World()
        var automation = Self.loop()
        automation.destination = .thread(AgentID())
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.thread = .gone
        world.editDuringLookup = true
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-5))]
        await engine.tick()
        #expect(world.started.isEmpty && world.notes.isEmpty)
        #expect(await engine.status(of: world.automations[0]).state != .paused)
        await engine.tick()
        #expect(world.started.count == 1)
    }

    @Test func threadDestination() async {
        let world = World()
        var automation = Self.loop()
        automation.destination = .thread(AgentID(rawValue: "t"))
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.thread = .busy
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-9)), Self.labeled(2, at: world.now.addingTimeInterval(-5))]
        await engine.tick()
        #expect(world.started.isEmpty)
        world.thread = .idle
        world.advance(61)
        await engine.tick()
        #expect(world.started.map(\.count) == [2])
        world.thread = .gone
        world.advance(61)
        world.items.append(Self.labeled(3, at: world.now.addingTimeInterval(-5)))
        await engine.tick()
        world.advance(61)
        await engine.tick()
        #expect(await engine.status(of: automation).state == .paused)
    }

    /// Editing the trigger takes a new baseline; Pause all stops every check.
    @Test func editsAndPauseAll() async throws {
        let world = World()
        world.automations = [Self.loop()]
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(61)
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-5), label: "ready")]
        world.automations = [Self.loop(labels: ["ready"])]
        await engine.tick()
        #expect(world.started.isEmpty)
        try await engine.setAllPaused(true)
        let reads = world.reads
        world.advance(3600)
        await engine.tick()
        let paused = await engine.status(of: world.automations[0])
        #expect(world.reads == reads && paused.state == .paused)
    }

    /// Cursors, pending events and limits outlive a restart; catch-up reaches back 24 hours.
    @Test func restartCatchesUpADay() async {
        let world = World()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString).json")
        world.automations = [Self.loop()]
        var engine = await Self.engine(world, url: url)
        await engine.tick()
        // The app is closed for two days; one issue was labeled each day.
        world.advance(2 * 24 * 3600)
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-30 * 3600)),
                       Self.labeled(2, at: world.now.addingTimeInterval(-2 * 3600))]
        engine = await Self.engine(world, url: url)
        await engine.tick()
        #expect(world.started.flatMap { $0.map { $0.number } } == [2])
    }

    // MARK: Goal loops

    static func goal(target: Double = 300, interval: Int = 3600, source: LoopMetricSpec.Source = .command("scripts/bench --p95"),
                     onSlip: Bool = true, continues: Bool = false, cap: Int = 6) -> Automation {
        var automation = Automation(id: AutomationID(rawValue: "6F1B3C2A-8D4E-4F51-9A0B-2C7D5E8F1A33"), name: "Checkout latency",
                                    prompt: "make checkout fast", cwd: "/tmp", trigger: .manual)
        var budget = LoopBudget.default
        budget.cyclesPerDay = cap
        automation.loop = LoopSpec(goal: "p95 under 300 ms",
                                   metric: LoopMetricSpec(source: source, unit: "ms", target: target, intervalSeconds: interval),
                                   budget: budget, onSlip: onSlip, continues: continues)
        return automation
    }

    /// Reads the next value an hour later, with no run still going.
    static func reading(_ value: Double, _ world: World, _ engine: AutomationTriggers, after seconds: TimeInterval = 3600) async {
        world.with {
            $0.metric = .success(value)
            $0.live = [:]
        }
        world.advance(seconds)
        await engine.tick()
    }

    static func titles(_ world: World) -> [String] { world.with { $0.started.flatMap { $0.map(\.title) } } }
    /// The loop's banners, without the daily digest.
    static func loopNotes(_ world: World) -> [String] { world.with { $0.loopNotes.filter { !$0.hasPrefix("digest") } } }

    @Test func aSlipFiresOneCycleAndNotAgainWhileItStaysSlipped() async {
        let world = World()
        world.automations = [Self.goal()]
        world.metric = .success(290)
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(Self.titles(world).isEmpty)

        await Self.reading(320, world, engine) // 6.7% past the target
        #expect(Self.titles(world) == ["Metric slipped: 320 ms, target 300 ms"])
        #expect(Self.loopNotes(world).last == "goalSlipped: Checkout latency slipped")
        await Self.reading(330, world, engine)
        #expect(Self.titles(world).count == 1)
        await Self.reading(310, world, engine) // within 5% of the target: no slip
        #expect(Self.titles(world).count == 1)
        await Self.reading(340, world, engine) // past it again: a new slip
        #expect(Self.titles(world) == ["Metric slipped: 320 ms, target 300 ms", "Metric slipped: 340 ms, target 300 ms"])

        let values = world.with { $0.readings.map(\.value) }
        #expect(values == [290, 320, 330, 310, 340])
        #expect(world.with { $0.heard == $0.readings })
        #expect(world.with { $0.journal.map(\.kind) } == [.goalMet, .goalSlipped, .goalSlipped])
    }

    @Test func meetingTheTargetSetsMetAndNotifiesOnce() async {
        let world = World()
        world.automations = [Self.goal()]
        world.metric = .success(412)
        let engine = await Self.engine(world)
        await engine.tick()
        // A new loop short of its target starts its first cycle, with no "slipped" banner.
        #expect(Self.titles(world) == ["Metric slipped: 412 ms, target 300 ms"])
        #expect(Self.loopNotes(world).isEmpty)
        #expect(world.with { $0.journal.map(\.text) } == ["Started at 412 ms, target 300 ms"])

        await Self.reading(288, world, engine)
        await Self.reading(280, world, engine)
        #expect(Self.loopNotes(world) == ["goalMet: Checkout latency met its goal"])
        #expect(world.with { $0.journal.filter { $0.kind == .goalMet }.map(\.text) } == ["Goal met: 288 ms, target 300 ms"])
        #expect(Self.titles(world).count == 1)
    }

    @Test func threeFailedReadingsInARowPauseTheLoop() async throws {
        let world = World()
        let automation = Self.goal()
        world.automations = [automation]
        world.metric = .failure(AutomationTriggers.SourceError("The metric took longer than 120 seconds to read.", permanent: false))
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(3600)
        await engine.tick()
        #expect(await engine.status(of: automation).state == .active)
        world.advance(3600)
        await engine.tick()

        let status = await engine.status(of: automation)
        #expect(status.state == .paused)
        #expect(status.reason == "Its metric failed 3 readings in a row: The metric took longer than 120 seconds to read.. Fix it, then resume.")
        #expect(Self.loopNotes(world) == ["guardrail: Checkout latency paused"])
        // Each failure is a gap in the readings.
        #expect(world.with { $0.readings.map(\.value) } == [nil, nil, nil])
        world.advance(3600)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 3)

        try await engine.resume(automation.id)
        await Self.reading(290, world, engine, after: 60)
        #expect(world.with { $0.metricReads } == 4)
        #expect(await engine.status(of: automation).state == .active)
    }

    @Test func readingsKeepTheMetricsIntervalAndDontCatchUp() async {
        let world = World()
        world.automations = [Self.goal(interval: 600)]
        world.metric = .success(290)
        let engine = await Self.engine(world)
        await engine.tick()
        world.advance(300)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 1)
        world.advance(300)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 2)
        // The Mac slept through many readings: one now, the next an interval later.
        world.advance(5 * 3600)
        await engine.tick()
        world.advance(60)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 3)
        world.advance(600)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 4)
    }

    @Test func continueStartsTheNextCycleWhenOneEndsUpToTheDailyCap() async {
        let world = World()
        world.automations = [Self.goal(onSlip: false, continues: true, cap: 3)]
        world.metric = .success(412)
        let engine = await Self.engine(world)
        await engine.tick()
        let start = world.with { $0.now.timeIntervalSince1970 }
        // A cycle that found nothing to do doesn't continue.
        world.with { $0.cycles = [LoopCycle(number: 1, startedAt: start, endedAt: start + 30, phase: .nothingToDo)] }
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world).isEmpty)

        world.with { $0.cycles.append(LoopCycle(number: 2, startedAt: start + 60, endedAt: start + 90, phase: .done)) }
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world) == ["Continues after cycle 2"])
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world).count == 1)

        // Three started today with a cap of three: it stops, and says so once.
        world.with { $0.cycles.append(LoopCycle(number: 3, startedAt: start + 200, endedAt: start + 230, phase: .done)) }
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world).count == 1)
        #expect(Self.loopNotes(world) == ["guardrail: Checkout latency stopped continuing"])
        world.with { $0.cycles.append(LoopCycle(number: 4, startedAt: start + 300, endedAt: start + 330, phase: .done)) }
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world).count == 1)
        #expect(Self.loopNotes(world).count == 1)
    }

    @Test func aCycleThatEndedDuringPauseAllStillContinuesAfterIt() async throws {
        let world = World()
        world.automations = [Self.goal(onSlip: false, continues: true)]
        world.metric = .success(412)
        let engine = await Self.engine(world)
        await engine.tick()
        let start = world.with { $0.now.timeIntervalSince1970 }
        try await engine.setAllPaused(true)
        world.with { $0.cycles = [LoopCycle(number: 1, startedAt: start, endedAt: start + 30, phase: .done)] }
        world.advance(60)
        try await engine.setAllPaused(false)
        await Self.reading(412, world, engine, after: 60)
        #expect(Self.titles(world) == ["Continues after cycle 1"])
    }

    @Test func readNowBeforeASuggestReusesAFreshReadingAndBeforeReflectSetsTheBaseline() async throws {
        let world = World()
        let automation = Self.goal()
        world.automations = [automation]
        world.metric = .success(290)
        let engine = await Self.engine(world)
        let first = try await engine.readNow(automation, before: .suggest)
        #expect(first?.value == 290)
        world.advance(30)
        #expect(try await engine.readNow(automation, before: .suggest) == first)
        #expect(world.with { $0.metricReads } == 1)
        #expect(world.with { $0.journal.map(\.text) } == ["290 ms before Suggest", "Goal met: 290 ms, target 300 ms"])

        world.advance(120)
        world.metric = .success(270)
        #expect(try await engine.readNow(automation, before: .reflect)?.value == 270)
        // 310 is within 5% of the target, but 15% worse than after the last change: a slip.
        await Self.reading(310, world, engine)
        #expect(Self.titles(world) == ["Metric slipped: 310 ms, target 300 ms"])
    }

    @Test func aValueAStepThreadReadCountsLikeAReading() async throws {
        let world = World()
        let automation = Self.goal(source: .agent(description: "p95 from the analytics MCP server"))
        world.automations = [automation]
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(world.with { $0.metricReads } == 0)
        #expect(try await engine.readNow(automation) == nil)

        try await engine.recordReading(automation, value: 280, before: .reflect)
        #expect(world.with { $0.readings.map(\.value) } == [280])
        #expect(world.with { $0.heard.count } == 1)
        #expect(Self.loopNotes(world) == ["goalMet: Checkout latency met its goal"])
    }

    @Test func theDigestIsBuiltAtNineOnceADayWhenSomethingChanged() async {
        let world = World() // 08:00 UTC
        world.automations = [Self.goal()]
        world.metric = .success(412)
        let engine = await Self.engine(world)
        await engine.tick()
        #expect(world.with { $0.digests.isEmpty })

        await Self.reading(400, world, engine) // 09:00
        let digests = world.with { $0.digests }
        #expect(digests.map(\.day) == ["2027-01-15"])
        #expect(digests.first?.items.map(\.line) == ["Checkout latency: 412 → 400 ms"])
        #expect(world.with { $0.loopNotes.filter { $0.hasPrefix("digest") } } == ["digest: Today's digest"])
        await Self.reading(390, world, engine)
        #expect(world.with { $0.digests.count } == 1)
    }

    @Test func reviewedRunPendingRestoresEventWhenDeliveryGuardChanges() async throws {
        let world = World()
        let automation = Self.loop()
        world.automations = [automation]
        let engine = await Self.engine(world)
        let host = AutomationTriggers.Host(
            automations: { world.with { $0.automations } },
            liveRuns: { id in world.with { $0.live[id] ?? [] } },
            threadState: { _ in .idle },
            start: { _, _, _ in },
            recordFailure: { _, event, message in world.with { $0.failures.append("\(event?.id ?? "-"): \(message)") } },
            notify: { title, _ in world.with { $0.notes.append(title) } },
            holdReason: { _ in world.with { $0.hold } }
        )
        var guarded = host
        guarded.validateDelivery = { _ in }
        guarded.reviewedStart = { _, _, _, _ in
            throw AgentStartFailure(message: AutomationDeliveryReview.changed)
        }
        await engine.install(guarded)

        await engine.tick()
        world.advance(61)
        world.items = [Self.labeled(1, at: world.now.addingTimeInterval(-5))]
        world.hold = "Paused temporarily"
        await engine.tick()
        world.hold = nil
        let pending = try #require(await engine.status(of: automation).pending.first)
        let scope = try #require(AutomationDeliveryScope(request: .runEvent(eventID: pending.id),
                                                         automation: automation, runs: [], cycles: []))
        await #expect(throws: AgentStartFailure.self) {
            try await engine.runPending(automation, eventID: pending.id, scope: scope)
        }
        let status = await engine.status(of: automation)
        #expect(status.pending.map(\.id) == [pending.id], "stale review rejection must not consume the pending event")
        #expect(status.runsToday == 0)
        #expect(world.with { $0.failures.isEmpty }, "stale review rejection must not record a spurious failed run")
    }

    @Test func multiGroupBatchStopsWhenHoldAppearsAfterFirstStart() async throws {
        let world = World()
        var automation = Self.loop()
        automation.limits = AutomationLimits(maxConcurrent: 2, maxPerDay: 5)
        world.automations = [automation]
        let engine = await Self.engine(world)
        let host = AutomationTriggers.Host(
            automations: { world.with { $0.automations } },
            liveRuns: { id in world.with { $0.live[id] ?? [] } },
            threadState: { _ in .idle },
            start: { automation, events, _ in
                world.with { w in
                    w.started.append(events)
                    w.live[automation.id, default: []].append(events.first?.id)
                    w.hold = "Run history unreadable"
                }
            },
            recordFailure: { _, event, message in world.with { $0.failures.append("\(event?.id ?? "-"): \(message)") } },
            notify: { title, _ in world.with { $0.notes.append(title) } },
            holdReason: { _ in world.with { $0.hold } }
        )
        await engine.install(host)

        await engine.tick()
        world.advance(61)
        world.items = [1, 2].map { Self.labeled($0, at: world.now.addingTimeInterval(-5)) }
        await engine.tick()
        #expect(world.with { $0.started.count } == 1, "second group must not claim after holdReason appears")
        let status = await engine.status(of: automation)
        #expect(status.pending.count == 1)
        #expect(status.state == .paused && status.reason == "Run history unreadable")
    }
}
