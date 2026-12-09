import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// How long the host takes to open for the app, and how long a thread takes to start, measured on a real host process
/// (`SessionHost.run` with the host's own services, as `ShepherdHost.main` runs it) the way the app uses it: over `host.sock`.
///
/// Each host runs in a process of its own (an exit test) that writes `StartTimeline` marks to a file as it goes, so the steps a
/// start is made of have timestamps from the host itself; this process polls the socket, says hello as the app does, creates
/// threads and reads their first snapshot, on the same clock (`DispatchTime`'s uptime, which both processes share).
///
/// `SHEPHERD_START_TIMING=1` runs the benchmark (`measuresHostAndThreadStarts`) and prints the table; add
/// `SHEPHERD_START_TIMING_ENGINE=<staged pi-engine dir>` to start the real pi engine instead of the stub, and
/// `SHEPHERD_START_TIMING_RUNS` for a number of runs other than 5. The regression test runs everywhere but CI.
@Suite("Host and thread start timing", .serialized, .timeLimit(.minutes(20)))
struct HostStartTimingTests {
    // MARK: Benchmark

    static let benchmark = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING"] == "1"
    static let engine = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_ENGINE"]
    /// A built `Shepherd.app` whose own executable is the host (`Shepherd --host`), for the start-up that happens before
    /// `SessionHost.run`: the process's launch, its libraries. Without a paired Mac in its folder, so that it opens no listener and
    /// advertises nothing on this network.
    static let app = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_APP"]
    /// Spaces (small git checkouts) each host starts with; `SHEPHERD_START_TIMING_SPACES`.
    static var spaceCount: Int { ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_SPACES"].flatMap(Int.init) ?? 6 }
    static var runs: Int { ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_RUNS"].flatMap(Int.init) ?? 5 }

    @Test(.enabled(if: benchmark, "set SHEPHERD_START_TIMING=1"))
    func measuresHostAndThreadStarts() async throws {
        var report: [String] = ["engine: \(Self.engine.map { "real pi (\($0))" } ?? "stub pi"), \(Self.runs) runs each, \(Self.spaceCount) spaces, load average \(Self.loadAverage)"]
        defer {
            let text = report.joined(separator: "\n")
            print("\n" + text + "\n")
            if let out = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_OUT"] { try? text.write(toFile: out, atomically: true, encoding: .utf8) }
        }

        // a. Host start to the app's first hello, with no threads and with thirty saved ones.
        for threads in [0, 30] {
            var bound: [Double] = [], connected: [Double] = [], spawn: [Double] = [], marks: [String: [Double]] = [:]
            for _ in 0..<Self.runs {
                let outcome = try await Self.run(threads: threads, recovering: 0, scenario: .hello)
                spawn.append(outcome.spawnToEntered)
                bound.append(outcome.bound)
                connected.append(outcome.connected)
                for (name, value) in outcome.hostMarks { marks[name, default: []].append(value) }
            }
            report.append("")
            report.append("a. host start -> first hello, \(threads) saved threads (ms from the host's own start)")
            report.append(Self.row("socket accepting", bound))
            report.append(Self.row(Self.app == nil ? "first hello answered + state" : "(a built app's host takes no hello from here)", connected))
            report.append(Self.row(Self.app == nil ? "(test runner spawn -> host entered)" : "process spawn -> SessionHost.run (exec, dyld, static init)", spawn))
            for name in Self.hostMarkOrder { if let values = marks[name] { report.append(Self.row("  host mark \(name)", values)) } }
        }

        // b. New threads: the first in a host, and the ones after it; with a worktree; and a saved thread opened.
        if Self.app != nil { return }
        var steps: [String: [Double]] = [:]
        var firstCreate: [Double] = [], firstReady: [Double] = [], firstSnapshot: [Double] = []
        var laterCreate: [Double] = [], laterReady: [Double] = [], laterSnapshot: [Double] = []
        var sendAccepted: [Double] = []
        var treeCreate: [Double] = [], treeSnapshot: [Double] = [], openSnapshot: [Double] = []
        for _ in 0..<Self.runs {
            let outcome = try await Self.run(threads: 30, recovering: 0, scenario: .threads)
            for (index, thread) in outcome.threads.enumerated() {
                switch thread.kind {
                case .plain where index == 0:
                    firstCreate.append(thread.created); firstSnapshot.append(thread.snapshot); firstReady.append(thread.ready)
                    sendAccepted.append(thread.sendAccepted)
                case .plain:
                    laterCreate.append(thread.created); laterSnapshot.append(thread.snapshot); laterReady.append(thread.ready)
                    sendAccepted.append(thread.sendAccepted)
                case .worktree: treeCreate.append(thread.created); treeSnapshot.append(thread.snapshot)
                case .saved: openSnapshot.append(thread.snapshot)
                }
                if thread.kind != .saved { for (label, value) in thread.steps { steps[label, default: []].append(value) } }
            }
        }
        report.append("")
        report.append("b. new thread (ms from the create request, 30 saved threads in the host)")
        report.append(Self.row("first thread in a host: request -> created reply", firstCreate))
        report.append(Self.row("first thread in a host: request -> pi ready", firstReady))
        report.append(Self.row("first thread in a host: request -> first snapshot", firstSnapshot))
        report.append(Self.row("later threads: request -> created reply", laterCreate))
        report.append(Self.row("later threads: request -> pi ready", laterReady))
        report.append(Self.row("later threads: request -> first snapshot", laterSnapshot))
        report.append(Self.row("new thread: request -> a message sent at once is accepted", sendAccepted))
        report.append(Self.row("worktree thread: request -> created reply", treeCreate))
        report.append(Self.row("worktree thread: request -> first snapshot", treeSnapshot))
        report.append(Self.row("saved thread opened: first snapshot", openSnapshot))
        report.append("  steps of a plain thread (all threads):")
        for label in steps.keys.sorted(by: Self.stepPrecedes) { report.append(Self.row("    " + label, steps[label] ?? [])) }

        // c. A restarted host relaunches the threads that were working.
        var usable: [Double] = [], lastUsable: [Double] = [], extra = 0, recoveryMarks: [String: [Double]] = [:]
        for _ in 0..<Self.runs {
            let outcome = try await Self.run(threads: 30, recovering: 5, scenario: .recovery)
            usable.append(contentsOf: outcome.recoveryReady)
            lastUsable.append(outcome.recoveryReady.max() ?? .nan)
            extra += outcome.extraSpawns
            for (name, value) in outcome.hostMarks { recoveryMarks[name, default: []].append(value) }
            #expect(outcome.extraSpawns == 0, "no thread gets a second pi")
            #expect(outcome.recoveryReady.count == 5)
        }
        report.append("")
        report.append("c. host restart, 5 of 30 threads recovering (ms from the host's own start)")
        report.append(Self.row("each recovering thread usable (pi ready)", usable))
        report.append(Self.row("last of the five usable", lastUsable))
        report.append("  pi processes beyond one per thread, all runs: \(extra)")
        for name in Self.hostMarkOrder { if let values = recoveryMarks[name] { report.append(Self.row("  host mark \(name)", values)) } }
    }

    static var loadAverage: String {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3 else { return "?" }
        return loads.map { String(format: "%.0f", $0) }.joined(separator: "/")
    }

    // MARK: Regression

    /// One host on thirty saved threads opens its socket and answers the app's hello, and starts a thread, each well inside a bound
    /// ten times what they take, so a slow machine passes and a start that waits on work it should not (the fleet's first scan
    /// ahead of the app's hello, a settings read on every thread) fails.
    @Test(.timingSensitive)
    func aHostWithThirtyThreadsAnswersTheAppAndStartsAThreadQuickly() async throws {
        let outcome = try await Self.run(threads: 30, recovering: 0, scenario: .threads, threadKinds: [.plain, .plain])
        #expect(outcome.bound < Self.socketBound, "host.sock accepted after \(Int(outcome.bound)) ms")
        #expect(outcome.connected < Self.helloBound, "the app's first hello and state came after \(Int(outcome.connected)) ms")
        for thread in outcome.threads {
            #expect(thread.snapshot < Self.threadBound, "a new thread's first snapshot came after \(Int(thread.snapshot)) ms: \(thread.steps)")
            // The composer never waits for pi: a message sent the moment the thread exists is taken at once, pi started or not.
            #expect(thread.sendAccepted < Self.sendBound, "a message sent to a new thread was taken after \(thread.sendAccepted.isFinite ? "\(Int(thread.sendAccepted)) ms" : "never")")
        }
        #expect(outcome.threads.count == 2)
    }

    static let socketBound = 5_000.0
    static let helloBound = 5_000.0
    static let threadBound = 5_000.0
    static let sendBound = 1_000.0

    // MARK: A run

    enum Scenario: Equatable { case hello, threads, recovery, wake(historyBytes: Int) }
    enum ThreadKind { case plain, worktree, saved }

    struct ThreadTiming: Sendable {
        var kind: ThreadKind
        /// From the create request to the reply that names the thread, to pi serving it, and to the first snapshot a client can draw.
        var created = 0.0, ready = 0.0, snapshot = 0.0
        /// From the create request to the host taking a message sent as soon as the reply came (`.infinity`: never taken).
        var sendAccepted = Double.infinity
        /// The step each pair of marks the host wrote for this thread brackets, in ms.
        var steps: [(String, Double)] = []
    }

    struct Outcome: Sendable {
        var spawnToEntered = 0.0
        /// All in ms from the host process entering its start-up.
        var bound = 0.0, connected = 0.0
        var hostMarks: [(String, Double)] = []
        var threads: [ThreadTiming] = []
        var recoveryReady: [Double] = []
        var extraSpawns = 0
        var wake = WakeTiming()
    }

    /// A saved thread opened again, its pi not running, all in ms from opening it: its history drawn by this Mac's app (read
    /// from pi's session file) and by a phone or another Mac (the host's preview), a message sent at once taken by the host,
    /// and pi serving it. `stalled`: how many answers said pi was stuck (`native_stalled`).
    struct WakeTiming: Sendable {
        var historyHere = Double.nan, historyRemote = Double.nan, sendAccepted = Double.nan, served = Double.nan
        var sendWaitedForPi = false
        var stalled = 0
        var rows = 0
    }

    static func run(threads: Int, recovering: Int, scenario: Scenario,
                    threadKinds: [ThreadKind] = [.plain, .plain, .plain, .worktree, .saved]) async throws -> Outcome {
        let fixture = try Fixture.make(threads: threads, recovering: recovering, pairedMac: Self.app == nil)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        if case .wake(let bytes) = scenario { try fixture.writeHistory(for: fixture.dormant[0], bytes: bytes) }
        let outcome = Locked(Outcome())
        let failure = Locked<Error?>(nil)
        let socket = fixture.dir.appendingPathComponent("host.sock").path
        try #require(socket.utf8.count < 100, "a unix socket path is capped at 104 bytes")
        let timeline = fixture.dir.appendingPathComponent("timeline")
        let spawnedAt = Locked(DispatchTime.now().uptimeNanoseconds)
        let observer = Task {
            do {
                try await Self.observe(fixture, socket: socket, timeline: timeline, scenario: scenario, kinds: threadKinds, spawnedAt: spawnedAt, into: outcome)
            } catch {
                failure.withValue { $0 = error }
            }
            FileManager.default.createFile(atPath: fixture.dir.appendingPathComponent("stop").path, contents: nil)
        }
        spawnedAt.withValue { $0 = DispatchTime.now().uptimeNanoseconds }
        if let app = Self.app {
            try await Self.runApp(app, in: fixture.dir)
        } else {
            await #expect(processExitsWith: .success) { [dir = fixture.dir.path as String, parent = getpid() as Int32, engine = Self.engine as String?] in
                await Self.runHost(directory: dir, parent: parent, engine: engine)
            }
        }
        observer.cancel()
        await observer.value
        // For reading a run's marks: the last run of each scenario.
        if let dump = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_DUMP"] {
            let target = URL(fileURLWithPath: dump).appendingPathComponent("timeline-\(scenario)-\(threads)")
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: timeline, to: target)
        }
        if let error = failure.current { throw error }
        return outcome.current
    }

    // MARK: The observer (this process)

    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(_ from: UInt64, _ to: UInt64) -> Double { Double(Int64(bitPattern: to &- from)) / 1_000_000 }

    /// The time `condition` first held.
    static func firstTime(_ what: String, timeout: Duration = .seconds(60), poll: Duration = .milliseconds(2),
                          _ condition: () async throws -> Bool) async throws -> UInt64 {
        var held: UInt64?
        try await eventually(what, timeout: timeout, poll: poll) {
            guard try await condition() else { return false }
            held = now
            return true
        }
        return held ?? now
    }

    private static func observe(_ fixture: Fixture, socket: String, timeline: URL, scenario: Scenario, kinds: [ThreadKind],
                                spawnedAt: Locked<UInt64>, into outcome: Locked<Outcome>) async throws {
        let marks = { Timeline.read(timeline) }
        try await eventually("the host process to start", timeout: .seconds(60)) { marks().first(Self.app == nil ? "child.entered" : "host.run") != nil }
        let entered = try #require(marks().first(Self.app == nil ? "child.entered" : "host.run"))
        outcome.withValue { $0.spawnToEntered = ms(spawnedAt.current, entered) }

        let bound = try await firstTime("host.sock to accept") { RemoteHostClient.localSocketAnswers(socket) }
        let client = RemoteHostClient(localSocket: socket)
        defer { client.disconnect() }
        // A built app's host answers only its own app's executable: its start is read from its marks alone.
        if Self.app == nil { _ = try await client.connect(host: "", port: 0, token: "", clientName: "start-timing", fetchesState: true) }
        let connected = now
        outcome.withValue { $0.bound = ms(entered, bound); $0.connected = ms(entered, connected) }

        switch scenario {
        case .wake:
            let timing = try await Self.wake(fixture.dormant[0], fixture: fixture, socket: socket)
            outcome.withValue { $0.wake = timing }
        case .hello:
            // The fleet's scan and the rest of start-up finish behind the hello: wait for them so their marks are in.
            try await eventually("the host to finish starting", timeout: .seconds(60)) { marks().first("host.recovered") != nil && marks().first("fleet.start-end") != nil }
            let all = marks()
            outcome.withValue { out in
                out.hostMarks = Self.hostMarkOrder.compactMap { name in all.first(name).map { (name, ms(entered, $0)) } }
            }
        case .threads:
            var timings: [ThreadTiming] = []
            for (index, kind) in kinds.enumerated() {
                timings.append(try await Self.startThread(kind, index: index, fixture: fixture, client: client, timeline: timeline))
            }
            outcome.withValue { $0.threads = timings }
        case .recovery:
            let ids = Set(fixture.recovering.map(\.id.rawValue))
            try await eventually("the recovering threads' pi to serve", timeout: .seconds(90)) {
                ids.allSatisfy { id in marks().first("pi.ready", detail: id) != nil }
            }
            // A second pi for any of them would start about now; settle on a snapshot of each, then count.
            for agent in fixture.recovering {
                _ = try await firstTime("a snapshot of a recovered thread") {
                    if case .snapshot? = try? await client.nativeThread(agentID: agent.id, request: .snapshot()) { return true }
                    return false
                }
            }
            let all = marks()
            let spawns = all.all("pi.spawned")
            outcome.withValue { out in
                out.recoveryReady = ids.compactMap { id in all.first("pi.ready", detail: id).map { ms(entered, $0) } }
                out.extraSpawns = spawns.count - ids.count
                out.hostMarks = Self.hostMarkOrder.compactMap { name in all.first(name).map { (name, ms(entered, $0)) } }
            }
        }
    }

    private static func startThread(_ kind: ThreadKind, index: Int, fixture: Fixture, client: RemoteHostClient, timeline: URL) async throws -> ThreadTiming {
        var timing = ThreadTiming(kind: kind)
        let request = now
        let id: AgentID
        switch kind {
        case .plain:
            id = try await client.createAgent(spaceID: fixture.spaces[index % fixture.spaces.count].id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil)
        case .worktree:
            id = try await client.createAgent(spaceID: fixture.spaces[0].id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil,
                                              worktreeBranch: "timing-\(index)", worktreeBase: nil, worktreeFetchFirst: false)
        case .saved:
            id = fixture.dormant[0].id
        }
        let created = now
        if kind == .plain {
            // As a person types into the new thread at once: sent before pi serves it, with what a client knows then.
            // pi already serving it (a fast stub) wants its own session: the client then sends as it would to a ready thread.
            func send(_ session: String, _ generation: String) async -> NativeThreadResult? {
                try? await client.nativeThread(agentID: id, request: .send(expectedSessionID: session, generation: generation, operationID: UUID(),
                                                                           text: "tools:0 And then this", delivery: .followUp))
            }
            var answer = await send("", "")
            if case .failure("stale_session", _)? = answer,
               case .snapshot(value: let value)? = try? await client.nativeThread(agentID: id, request: .snapshot()) {
                answer = await send(value.piSessionID, value.generation)
            }
            if case .accepted? = answer { timing.sendAccepted = ms(request, now) }
        }
        let snapshot = try await firstTime("the first snapshot of a thread") {
            if case .snapshot? = try? await client.nativeThread(agentID: id, request: .snapshot()) { return true }
            return false
        }
        timing.created = ms(request, created)
        timing.snapshot = ms(request, snapshot)
        let all = Timeline.read(timeline)
        if let ready = all.first("pi.ready", detail: id.rawValue) { timing.ready = ms(request, ready) }
        if kind != .saved { timing.steps = all.steps(for: id.rawValue, requestedAfter: request) }
        return timing
    }

    /// Opens a saved thread as the apps do: this Mac's reads pi's session file itself, a phone or another Mac asks the host for its
    /// preview, then wakes pi and sends at once; a host that won't take the send yet gets it again once pi serves, as a client's
    /// waiting send goes.
    private static func wake(_ agent: Agent, fixture: Fixture, socket: String) async throws -> WakeTiming {
        var timing = WakeTiming()
        let cwd = fixture.spaces.first { $0.id == agent.spaceID }!.path
        let open = now
        let sessionsRoot = fixture.dir.appendingPathComponent("pi/sessions", isDirectory: true)
        let local = await PiSessionFile.previewLoader(sessionID: agent.effectivePiSessionID, cwd: cwd, sessionsRoot: sessionsRoot)()
        timing.historyHere = ms(open, now)
        timing.rows = local?.messages.count ?? 0
        let phone = RemoteHostClient(localSocket: socket)
        defer { phone.disconnect() }
        _ = try await phone.connect(host: "", port: 0, token: "", clientName: "wake-timing",
                                    capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.nativeThreadPreviewCapability], fetchesState: true)
        let opened = now
        func answer(_ request: NativeThreadRequest) async -> (NativeThreadResult?, String?) {
            do { return (try await phone.nativeThread(agentID: agent.id, request: request), nil) }
            catch RemoteHostClientError.rejected(let code, _) { return (nil, code) }
            catch { return (nil, "error") }
        }
        guard case (.snapshot(let preview)?, _) = await answer(.snapshot()) else { throw TimingFailure("no preview of the saved thread") }
        timing.historyRemote = ms(opened, now)
        _ = await answer(.subagentTranscript(expectedSessionID: preview.piSessionID, runID: NativeThreadStore.wakeRunID))
        var sent = await answer(.send(expectedSessionID: preview.piSessionID, generation: preview.generation, operationID: UUID(),
                                      text: "tools:0 Picking this back up", delivery: .followUp))
        if case (.accepted?, _) = sent { timing.sendAccepted = ms(opened, now) } else { timing.sendWaitedForPi = true }
        try await eventually("pi to serve the woken thread", timeout: .seconds(120), poll: .milliseconds(5)) {
            let (result, code) = await answer(.snapshot())
            if code == "native_stalled" { timing.stalled += 1 }
            if case .failure("native_stalled", _)? = result { timing.stalled += 1 }
            guard case .snapshot(let value)? = result, !value.isPreview, !value.piSessionID.isEmpty else { return false }
            timing.served = ms(opened, now)
            if timing.sendWaitedForPi {
                sent = await answer(.send(expectedSessionID: value.piSessionID, generation: value.generation, operationID: UUID(),
                                          text: "tools:0 Picking this back up", delivery: .followUp))
                if case (.accepted?, _) = sent { timing.sendAccepted = ms(opened, now) }
            }
            return true
        }
        return timing
    }

    struct TimingFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @Test(.enabled(if: benchmark, "set SHEPHERD_START_TIMING=1"))
    func measuresThreadWakes() async throws {
        var report: [String] = ["engine: \(Self.engine.map { "real pi (\($0))" } ?? "stub pi"), \(Self.runs) runs each, load average \(Self.loadAverage)"]
        defer {
            let text = report.joined(separator: "\n")
            print("\n" + text + "\n")
            if let out = ProcessInfo.processInfo.environment["SHEPHERD_START_TIMING_OUT"] { try? text.write(toFile: out, atomically: true, encoding: .utf8) }
        }
        for (label, bytes) in [("a saved thread, 200 KB of history", 200_000), ("a huge thread, 250 MB of history", 250_000_000)] {
            var runs: [WakeTiming] = []
            for _ in 0..<(bytes > 10_000_000 ? max(1, Self.runs / 2) : Self.runs) {
                runs.append(try await Self.run(threads: 30, recovering: 0, scenario: .wake(historyBytes: bytes)).wake)
            }
            report.append("")
            report.append("\(label) opened (ms from opening it; \(runs.first?.rows ?? 0) rows drawn)")
            report.append(Self.row("history on this Mac (pi's session file)", runs.map(\.historyHere)))
            report.append(Self.row("history on a phone or another Mac (the host's preview)", runs.map(\.historyRemote)))
            report.append(Self.row("a message sent at once is taken", runs.map(\.sendAccepted)))
            report.append("    taken only once pi served: \(runs.filter(\.sendWaitedForPi).count) of \(runs.count)")
            report.append(Self.row("pi serves the thread", runs.map(\.served)))
            report.append("    answers saying pi is stuck: \(runs.map(\.stalled).reduce(0, +))")
        }
    }

    // MARK: Timeline

    struct Timeline: Sendable {
        struct Mark: Sendable { let ns: UInt64, name: String, detail: String }
        let marks: [Mark]

        static func read(_ url: URL) -> Timeline {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return Timeline(marks: []) }
            return Timeline(marks: text.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, let ns = UInt64(parts[0]) else { return nil }
                return Mark(ns: ns, name: String(parts[1]), detail: String(parts[2]))
            })
        }

        func first(_ name: String, detail: String? = nil) -> UInt64? {
            marks.first { $0.name == name && (detail == nil || $0.detail == detail) }?.ns
        }

        func all(_ name: String) -> [Mark] { marks.filter { $0.name == name } }

        /// The marks one thread's start wrote (its own by id, and the request that began it), as the time between each and the one
        /// before.
        func steps(for agent: String, requestedAfter request: UInt64) -> [(String, Double)] {
            var chain: [(String, UInt64)] = []
            if let begin = marks.first(where: { $0.name == "thread.request" && $0.ns >= request })?.ns { chain.append(("thread.request", begin)) }
            for name in HostStartTimingTests.threadMarkOrder.dropFirst() {
                if let at = first(name, detail: agent) { chain.append((name, at)) }
            }
            chain.sort { $0.1 < $1.1 }
            return zip(chain, chain.dropFirst()).map { ("\($0.0) -> \($1.0)", HostStartTimingTests.ms($0.1, $1.1)) }
        }
    }

    static let hostMarkOrder = ["host.run", "host.preloaded", "host.server-started", "host.serve-begin", "host.configured", "host.listening",
                                "fleet.start-begin", "fleet.watching", "fleet.scan-begin", "fleet.scan-end", "fleet.links-started",
                                "fleet.active-announced", "fleet.start-end", "host.recovered"]
    static let threadMarkOrder = ["thread.request", "thread.added", "thread.prepared", "spawn.begin", "spawn.first-copy", "spawn.credential-fence",
                                  "spawn.home-prepared", "spawn.project-lookups", "spawn.command-built", "pi.spawned", "pi.ready", "thread.bound"]
    /// Steps in the order of the marks that open them (a thread with no worktree to prepare has no step from `thread.added`).
    static func stepPrecedes(_ a: String, _ b: String) -> Bool {
        func index(_ label: String) -> Int { threadMarkOrder.firstIndex(of: String(label.split(separator: " ").first ?? "")) ?? 0 }
        return (index(a), a) < (index(b), b)
    }

    static func row(_ label: String, _ values: [Double]) -> String {
        let sorted = values.filter { !$0.isNaN }.sorted()
        guard !sorted.isEmpty else { return "  \(label): no samples" }
        let median = sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        return "  \(label): median \(Int(median.rounded())) ms, worst \(Int((sorted.last ?? 0).rounded())) ms (n=\(sorted.count))"
    }

    // MARK: The workspace

    /// A scratch support folder: six small git checkouts as spaces, a paired Mac (which turns Fleet's content index on, so the host
    /// has a first scan to do), and `threads` saved threads spread over the spaces. The first `recovering` have unfinished work
    /// saved, which a host relaunches at start.
    struct Fixture: @unchecked Sendable {
        let dir: URL
        let spaces: [Space]
        let agents: [Agent]
        var recovering: [Agent] { Array(agents.prefix(recoveringCount)) }
        var dormant: [Agent] { Array(agents.dropFirst(recoveringCount)) }
        let recoveringCount: Int

        static func make(threads: Int, recovering: Int, spaceCount: Int = HostStartTimingTests.spaceCount, pairedMac: Bool = true) throws -> Fixture {
            let dir = try makeScratchDirectory("t")
            do { return try build(in: dir, threads: threads, recovering: recovering, spaceCount: spaceCount, pairedMac: pairedMac) } catch {
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
        }

        private static func build(in dir: URL, threads: Int, recovering: Int, spaceCount: Int, pairedMac: Bool) throws -> Fixture {
            let base = dir.appendingPathComponent("w", isDirectory: true)
            let fleet = dir.appendingPathComponent("fleet", isDirectory: true)
            try FileManager.default.createDirectory(at: fleet, withIntermediateDirectories: true)
            let peer = ["hostID": UUID().uuidString, "name": "Mac mini", "kind": "mac", "pairedAt": 1_700_000_000_000.0] as [String: Any]
            if pairedMac { try JSONSerialization.data(withJSONObject: ["peers": [peer]]).write(to: fleet.appendingPathComponent("peers.json")) }
            // The app's first launch has copied the user's pi in (`YourPiModel.runFirstLaunch`): a host that finds that not done holds
            // every thread's pi for up to thirty seconds. The host the test runs itself does the copy; a built app's finds this.
            let home = dir.appendingPathComponent("pi", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data(#"{"version":2,"copied":true,"copiedAt":"2024-01-01T00:00:00Z"}"#.utf8).write(to: home.appendingPathComponent(".shepherd-imports.json"))
            let failure = Locked<Error?>(nil)
            DispatchQueue.concurrentPerform(iterations: spaceCount) { n in
                do {
                    let root = base.appendingPathComponent("acme-web-\(n)", isDirectory: true)
                    try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
                    for (name, text) in ["README.md": "# acme-web-\(n)\n", "package.json": "{\"name\":\"acme-web-\(n)\"}\n", "src/index.ts": "export const n = \(n)\n"] {
                        try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
                    }
                    for args in [["init", "-q", "-b", "main"], ["add", "."],
                                 ["-c", "user.name=Acme", "-c", "user.email=dev@acme.example", "commit", "-qm", "initial"]] {
                        try git(args, in: root)
                    }
                } catch {
                    failure.withValue { $0 = $0 ?? error }
                }
            }
            if let error = failure.current { throw error }
            let spaces = (0..<spaceCount).map { Space(name: "acme-web-\($0)", path: base.appendingPathComponent("acme-web-\($0)", isDirectory: true).path) }
            var tabs: [ShepherdCore.Tab] = [], agents: [Agent] = []
            for n in 0..<threads {
                let space = spaces[n % spaces.count]
                let agentID = AgentID()
                let pane = LeafPane(cwd: space.path, agentID: agentID)
                let tab = ShepherdCore.Tab(spaceID: space.id, order: n / spaces.count, layout: .leaf(pane))
                tabs.append(tab)
                agents.append(Agent(id: agentID, name: "thread \(n)", spaceID: space.id, tabID: tab.id, paneID: pane.id,
                                    status: n < recovering ? .working : .idle))
            }
            try JSONEncoder().encode(ShepherdState(spaces: spaces, tabs: tabs, agents: agents)).write(to: dir.appendingPathComponent("state.json"))
            let store = AgentRecoveryStore(directory: dir.appendingPathComponent("agent-recovery", isDirectory: true))
            for agent in agents.prefix(recovering) {
                try store.save(AgentRecoveryStore.Checkpoint(sessionID: agent.effectivePiSessionID, active: true, items: [], pending: [],
                                                             paused: false, mode: .oneAtATime), for: agent.id)
            }
            return Fixture(dir: dir, spaces: spaces, agents: agents, recoveringCount: recovering)
        }

        /// A pi session of about `bytes` for `agent`, where the host's pi finds it: turns of a person's message and a long reply.
        func writeHistory(for agent: Agent, bytes: Int) throws {
            let cwd = spaces.first { $0.id == agent.spaceID }!.path
            let folder = PiSessionFile.projectDirectory(forCwd: PiHome.canonical(cwd), sessionsRoot: dir.appendingPathComponent("pi/sessions"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("2026-10-01T00-00-00-000Z_\(agent.effectivePiSessionID).jsonl")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            func line(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data("\n".utf8) }
            try handle.write(contentsOf: try line(["type": "session", "version": 3, "id": agent.effectivePiSessionID,
                                                   "timestamp": "2026-10-01T00:00:00.000Z", "cwd": PiHome.canonical(cwd)]))
            let reply = String(repeating: "The checkout flow now validates the card before it charges. ", count: max(1, min(bytes / 40, 70)))
            let usage: [String: Any] = ["input": 10, "output": 20, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 30,
                                        "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0]]
            var written = 0, turn = 0, parent: Any = NSNull()
            var chunk = Data()
            while written < bytes {
                let at = 1_790_000_000_000 + turn * 2
                let user = try line(["type": "message", "id": "u\(turn)", "parentId": parent, "timestamp": "2026-10-01T00:00:01.000Z",
                                     "message": ["role": "user", "content": [["type": "text", "text": "Step \(turn): keep going"]], "timestamp": at]])
                let assistant = try line(["type": "message", "id": "a\(turn)", "parentId": "u\(turn)", "timestamp": "2026-10-01T00:00:02.000Z",
                                          "message": ["role": "assistant", "content": [["type": "text", "text": reply]], "api": "openai-completions",
                                                      "provider": "fixture", "model": "fixture", "usage": usage, "stopReason": "stop", "timestamp": at + 1]])
                chunk.append(user); chunk.append(assistant)
                written += user.count + assistant.count
                parent = "a\(turn)"
                turn += 1
                if chunk.count > 4 << 20 { try handle.write(contentsOf: chunk); chunk.removeAll(keepingCapacity: true) }
            }
            try handle.write(contentsOf: chunk)
        }
    }

    // MARK: The host (child process)

    /// `Shepherd --host` from a built app, on the folder `dir`, until the `stop` file appears; then SIGTERM, as launchd stops it.
    private static func runApp(_ app: String, in dir: URL) async throws {
        try StubPi.installAsEngine()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: app).appendingPathComponent("Contents/MacOS/Shepherd")
        process.arguments = ["--host"]
        var environment = ProcessInfo.processInfo.environment
        environment["SHEPHERD_SUPPORT_DIR"] = dir.path
        environment["SHEPHERD_START_TIMELINE"] = dir.appendingPathComponent("timeline").path
        if engine == nil { environment["SHEPHERD_PI_ENGINE"] = TestProcess.piEngine.path }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let stop = dir.appendingPathComponent("stop").path
        try await eventually("the host's stop file", timeout: .seconds(170)) { access(stop, F_OK) == 0 || !process.isRunning }
        if process.isRunning { process.terminate() }
        try await eventually("the host to stop", timeout: .seconds(30)) { !process.isRunning }
    }

    /// The host as `ShepherdHost.main` starts it, in this process, which ends when the test process does, at a deadline, or on the
    /// `stop` file. Fleet does not advertise (no Bonjour, no iCloud) and the port it would listen on is one this process holds bound,
    /// so no TCP listener opens.
    private static func runHost(directory: String, parent: pid_t, engine: String?) async -> Never {
        let url = URL(fileURLWithPath: directory)
        setenv("SHEPHERD_START_TIMELINE", url.appendingPathComponent("timeline").path, 1)
        StartTimeline.mark("child.entered")
        let queue = DispatchQueue(label: "start-timing.child")
        let death = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: queue)
        death.setEventHandler { _exit(71) }
        death.activate()
        guard getppid() == parent else { _exit(70) }
        let hard = DispatchSource.makeTimerSource(queue: queue)
        hard.schedule(deadline: .now() + .seconds(170))
        hard.setEventHandler { _exit(72) }
        hard.activate()

        let blocked = blockPort()
        let socket = url.appendingPathComponent("shepherd.sock").path
        let state = url.appendingPathComponent("state.json")
        let server: SessionServer
        // The stub pi, which this process's `SHEPHERD_PI_ENGINE` names, unless the real engine is asked for.
        if engine == nil { do { try StubPi.installAsEngine() } catch { _exit(78) } }
        if let engine, let bundled = BundledPiEngine(contents: URL(fileURLWithPath: engine, isDirectory: true)) {
            let pi = PiSetup(engine: .bundled(bundled), home: url.appendingPathComponent("pi", isDirectory: true), yourPi: YourPiLocator(.fixed(nil)))
            server = SessionServer(socketPath: socket, stateURL: state, pi: pi)
        } else {
            server = SessionServer(socketPath: socket, stateURL: state)
        }
        server.configureFleet(name: "Timing", advertises: false)
        // The app's first launch copies the user's pi in before any pi starts (`YourPiModel.runFirstLaunch`); a host that finds that
        // not done holds every thread's pi for up to thirty seconds.
        _ = server.pi.copyYourPiOnce()
        let pieces = await MainActor.run { () -> Pieces in
            let settings = AppSettings(store: ScratchDefaults())
            settings.remoteListenerPort = Int(blocked)
            return Pieces(ShepherdHost.Services(settings: settings,
                                                mcpStore: MCPStore(dependencies: .app(pi: server.pi, openURL: { _ in }, copy: { _ in })),
                                                notifications: AgentNotifications(activate: {}), keepsAgentsRunning: { nil }))
        }
        SessionHost.run(server, respawn: pieces.respawn, configure: pieces.configure, threads: pieces.threads, automations: pieces.automations,
                        pullRequests: pieces.pullRequests, banners: pieces.banners, ready: {
            // The stop file ends the host as SIGTERM does: its sources exist from here on.
            let stopFile = url.appendingPathComponent("stop").path
            let watch = DispatchSource.makeTimerSource(queue: queue)
            watch.schedule(deadline: .now(), repeating: .milliseconds(20))
            watch.setEventHandler { if access(stopFile, F_OK) == 0 { watch.cancel(); kill(getpid(), SIGTERM) } }
            watch.activate()
        })
    }

    /// Binds a TCP socket on every interface at a port the kernel picks and never listens on it: any later bind of that port fails.
    private static func blockPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard fd >= 0, bound else { _exit(77) }
        return UInt16(bigEndian: address.sin_port)
    }

    /// What `ShepherdHost.main` hands `SessionHost.run`, made on the main actor and used off it, as the exit test must.
    private struct Pieces: @unchecked Sendable {
        let respawn: @MainActor @Sendable (Agent) -> AgentSpawn
        let configure: @MainActor @Sendable (SessionServer) -> Void
        let threads: @MainActor @Sendable (SessionServer) -> ThreadHosting
        let automations: @MainActor @Sendable (SessionServer) -> AutomationHosting
        let pullRequests: @MainActor @Sendable (SessionServer) -> PullRequestLinkHosting
        let banners: @MainActor @Sendable (SessionServer) -> ThreadBanners.Sink

        @MainActor init(_ services: ShepherdHost.Services) {
            respawn = { services.respawn($0) }
            configure = { services.configure($0) }
            threads = { services.threads($0) }
            automations = { services.automations($0) }
            pullRequests = { services.pullRequests($0) }
            banners = { services.banners($0) }
        }
    }
}
