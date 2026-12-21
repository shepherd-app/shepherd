import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Kestrel against pi inside Shepherd's own host: the real `SessionServer` starts each thread on each harness as the app
/// does, the same prompts go to both in alternating order, and every event either engine sends is timed where the host
/// reads it (`SessionServer.rpcProbe`). Opt-in; writes one JSON line per measurement under `KP_BENCH_OUT` for
/// `scripts/bench/summarize.py`. Never uses the person's Shepherd, its support folder or `~/.pi`; see
/// `scripts/bench/README.md` for the runs and what each needs.
///
///     KP_BENCH=offline|real|evals KP_BENCH_OUT=<dir> SHEPHERD_ENGINE_SMOKE=.build/pi-engine \
///       scripts/check.py ShepherdSessionsIntegrationTests HarnessBenchmarkTests
@Suite("Harness benchmark, pi against Kestrel", .serialized,
       .enabled(if: HarnessBench.mode != nil && EngineSmoke.engine != nil, "set KP_BENCH and SHEPHERD_ENGINE_SMOKE"))
struct HarnessBenchmarkTests {
    @Test(.timeLimit(.minutes(240))) func measure() async throws {
        let bench = try await HarnessBench.launch()
        defer { bench.stop() }
        switch HarnessBench.mode {
        case "evals": try await bench.evals()
        default: try await bench.scenarios()
        }
    }
}

// MARK: - Configuration

struct HarnessBench {
    static let env = ProcessInfo.processInfo.environment
    /// `offline` (the fixed-stream provider, `scripts/bench/fake-openai.mjs`), `real` (a signed-in model) or `evals`.
    static let mode = env["KP_BENCH"]
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var real: Bool { mode != "offline" }
    static var reps: Int { env["KP_BENCH_REPS"].flatMap(Int.init) ?? 10 }
    static var contextReps: Int { env["KP_BENCH_CONTEXT_REPS"].flatMap(Int.init) ?? reps }
    static var scenarios: Set<String> {
        Set((env["KP_BENCH_SCENARIOS"] ?? "start,trivial,long,tools,context").split(separator: ",").map(String.init))
    }
    /// The catalog id both harnesses are asked for (`openai-codex/<model>` for a ChatGPT plan).
    static var model: String { real ? env["KP_BENCH_MODEL"] ?? "openai-codex/gpt-6.3-astra" : "bench/bench" }
    static var thinking: ThinkingLevel { real ? env["KP_BENCH_THINKING"].flatMap(ThinkingLevel.init(rawValue:)) ?? .low : .off }
    static let engines: [AgentEngine] = [.pi, .kestrel]

    let host: ScratchServer
    let probe: Probe
    let kestrel: KestrelEngine
    let project: URL
    let output: FileHandle
    let provider: Process?
    let providerInput: Pipe?
    let providerLog: URL?
    let runID = ISO8601DateFormatter().string(from: Date())

    static func launch() async throws -> HarnessBench {
        let directory = try makeScratchDirectory("bench")
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let out = URL(fileURLWithPath: try #require(env["KP_BENCH_OUT"], "set KP_BENCH_OUT"), isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let file = out.appendingPathComponent("\(mode!)-\(stamp).jsonl")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let output = try FileHandle(forWritingTo: file)

        // Kestrel keeps large tool output and looks for its accounts under the home folder. Offline, a scratch one. A real
        // run keeps the person's, as the app does: Kestrel reads its ChatGPT sign-in only where it keeps it, and refuses
        // an account folder reached through a link. Its sessions are the scratch folder's either way (`--session-dir`).
        let home = directory.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let builtEngine = try #require(KestrelHost.binary).path
        let kestrelCommand = env["KP_BENCH_KESTREL"].map { [$0, KestrelEngine.argument] } ?? [builtEngine]
        var kestrel = KestrelEngine(command: kestrelCommand, home: directory.appendingPathComponent("kestrel", isDirectory: true))
        kestrel.shepherdTools = true
        if !real { kestrel.environment = ["CFFIXED_USER_HOME": home.path, "HOME": home.path] }

        let engine = try #require(EngineSmoke.engine)
        var provider: Process?, providerInput: Pipe?, providerLog: URL?
        let piHome = real ? URL(fileURLWithPath: env["KP_BENCH_PI_HOME"] ?? "/tmp/kpbench/pi-home", isDirectory: true)
                          : directory.appendingPathComponent("pi", isDirectory: true)
        let pi = PiSetup(engine: .bundled(engine), home: piHome)
        if !real {
            let log = out.appendingPathComponent("provider-\(stamp).jsonl")
            let process = Process()
            process.executableURL = engine.node
            process.arguments = [repository.appendingPathComponent("scripts/bench/fake-openai.mjs").path]
            process.environment = ["BENCH_PROVIDER_LOG": log.path]
            let input = Pipe(), stdout = Pipe()
            process.standardInput = input
            process.standardOutput = stdout
            try process.run()
            let first = try #require(String(data: stdout.fileHandleForReading.availableData, encoding: .utf8)?.split(separator: "\n").first)
            let port = try #require((try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])?["port"] as? Int)
            let base = "http://127.0.0.1:\(port)/v1"
            kestrel.endpointProviders = ["bench"]
            kestrel.environment["HARNESS_BASE_URL"] = base
            kestrel.environment["HARNESS_API_KEY"] = "bench-key"
            try pi.files.install()
            try """
                {"providers":{"bench":{"baseUrl":"\(base)","api":"openai-completions","apiKey":"bench-key",\
                "models":[{"id":"bench","name":"bench","reasoning":false,"input":["text"],"contextWindow":400000,"maxTokens":32000}]}}}
                """.write(to: piHome.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
            provider = process
            providerInput = input
            providerLog = log
        }
        let model = self.model
        let host = try ScratchServer(dir: directory, modelCatalog: { ModelListing(models: [model], defaultModel: model) }, pi: pi)
        host.server.harnesses[.kestrel] = KestrelHarness(kestrel)
        let probe = Probe()
        host.server.rpcProbe = probe.hook
        try await host.server.addSpace(Space(name: "bench", path: project.path))
        let bench = HarnessBench(host: host, probe: probe, kestrel: kestrel, project: project, output: output, provider: provider,
                                 providerInput: providerInput, providerLog: providerLog)
        bench.write(["kind": "run", "mode": mode!, "model": model, "thinking": thinking.rawValue, "reps": reps,
                     "kestrel": kestrelCommand.joined(separator: " "), "kestrelVersion": KestrelEngine.version,
                     "pi": engine.packageDirectory.path, "providerLog": providerLog?.path ?? NSNull()])
        return bench
    }

    func stop() {
        host.stop()
        try? providerInput?.fileHandleForWriting.close()
        if provider?.isRunning == true { provider?.terminate() }
        try? output.close()
    }

    func write(_ row: [String: Any]) {
        var row = row
        row["run"] = runID
        row["load1"] = Self.load()
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        output.write(data + Data("\n".utf8))
    }

    /// The one-minute load average: other work on the Mac skews every number here, so each row says how busy it was.
    static func load() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : -1
    }

    /// Waits (up to `KP_BENCH_QUIET_WAIT` seconds, 600 by default) for the load to drop under `KP_BENCH_MAX_LOAD`,
    /// when one is set, before a rep starts.
    func quiet() async throws {
        guard let limit = Self.env["KP_BENCH_MAX_LOAD"].flatMap(Double.init) else { return }
        let deadline = ContinuousClock.now + .seconds(Self.env["KP_BENCH_QUIET_WAIT"].flatMap(Int.init) ?? 600)
        while Self.load() > limit, ContinuousClock.now < deadline { try await Task.sleep(for: .seconds(5)) }
    }

    // MARK: - Threads

    struct Thread {
        let id: AgentID
        let session: SessionID
        let engine: AgentEngine
        let cwd: URL
    }

    func start(_ engine: AgentEngine, cwd: URL) async throws -> (Thread, started: ContinuousClock.Instant) {
        let config = NewAgentConfig(spaceID: host.server.state.spaces[0].id, workingDirectory: cwd.path,
                                    model: engine.qualified(Self.model), thinking: Self.thinking)
        let started = ContinuousClock.now
        let id = try await host.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        return (try thread(id, engine: engine, cwd: cwd), started)
    }

    func thread(_ id: AgentID, engine: AgentEngine, cwd: URL) throws -> Thread {
        let agent = try #require(host.server.state.agents.first { $0.id == id })
        #expect((agent.engine ?? .pi) == engine)
        let tab = try #require(host.server.state.tabs.first { $0.id == agent.tabID })
        let session = try #require(agent.paneID.flatMap { tab.layout.leaf(withID: $0)?.sessionID })
        return Thread(id: id, session: session, engine: engine, cwd: cwd)
    }

    func snapshot(_ thread: Thread) async throws -> NativeThreadSnapshot? {
        try await host.server.nativeThread(agentID: thread.id, request: .snapshot()).snapshotValue
    }

    /// Polls every two milliseconds until `condition`, and says when it first held.
    func until(_ what: String, _ thread: Thread, timeout: Duration = .seconds(120),
               _ condition: (NativeThreadSnapshot) -> Bool) async throws -> (NativeThreadSnapshot, ContinuousClock.Instant) {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = try await snapshot(thread), condition(value) { return (value, .now) }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw BenchFailure("\(thread.engine.rawValue): timed out waiting for \(what)")
    }

    static func bootstrapped(_ s: NativeThreadSnapshot) -> Bool {
        !s.piSessionID.isEmpty && s.stats != nil && s.commands != nil && s.thinkingLevels != nil && s.model != nil
    }

    // MARK: - Scenarios

    func scenarios() async throws {
        let wanted = Self.scenarios
        // Rep -1 warms both up (disk caches, the first node and Swift launches); the summary leaves it out and says so.
        for rep in -1..<Self.reps where !wanted.isDisjoint(with: ["start", "trivial", "long", "tools"]) {
            // Alternate which harness goes first, so neither always runs on a warmer machine.
            try await quiet()
            for (order, engine) in (rep % 2 == 0 ? Self.engines : Self.engines.reversed()).enumerated() {
                let cwd = try fixture(rep: rep + 1, engine: engine)
                let (thread, started) = try await start(engine, cwd: cwd)
                try await coldStart(thread, started: started, rep: rep, order: order)
                if wanted.contains("trivial") {
                    try await turn(thread, scenario: "trivial", rep: rep, order: order, text: Prompts.trivial) { text, _ in
                        text.lowercased().contains("ok")
                    }
                }
                if wanted.contains("long") {
                    try await turn(thread, scenario: "long", rep: rep, order: order, text: Prompts.long) { text, _ in text.count > 2000 }
                }
                if wanted.contains("tools") {
                    try await turn(thread, scenario: "tools", rep: rep, order: order, text: Prompts.tools) { _, _ in
                        ((try? String(contentsOf: cwd.appendingPathComponent("notes.md"), encoding: .utf8)) ?? "").contains("status: DONE")
                    }
                }
                try await retire(thread)
            }
        }
        if wanted.contains("context") { try await context() }
    }

    /// Start to usable, as the app sees it, then the same engine command started bare and asked `get_state`.
    func coldStart(_ thread: Thread, started: ContinuousClock.Instant, rep: Int, order: Int) async throws {
        let (state, stated) = try await until("state", thread) { !$0.piSessionID.isEmpty && $0.model != nil }
        let (_, usable) = try await until("bootstrap", thread, Self.bootstrapped)
        let launch = try #require(probe.launch(thread.session))
        let startup = Proc.sample(launch.pid)
        try await Task.sleep(for: .seconds(1))
        let idle = Proc.sample(launch.pid)
        // On a session of its own: Kestrel keeps a session to one engine at a time, and the thread's is still running.
        var rawError: String?
        let raw: Double?
        do { raw = try RawStart.measure(launch.params, session: state.piSessionID) } catch { raw = nil; rawError = String(describing: error) }
        write(["kind": "start", "scenario": "start", "harness": thread.engine.rawValue, "rep": rep, "order": order,
               "spawn_ms": ms(launch.at - started), "state_ms": ms(stated - started), "usable_ms": ms(usable - started),
               "raw_get_state_ms": raw ?? NSNull(), "raw_error": rawError ?? NSNull(), "startup_cpu_ms": startup.map { Double($0.cpuNanos) / 1e6 } ?? NSNull(),
               "idle_rss_mb": idle.map { Double($0.resident) / 1_048_576 } ?? NSNull(),
               "idle_footprint_mb": idle.map { Double($0.footprint) / 1_048_576 } ?? NSNull(),
               "process": idle?.name ?? NSNull(), "processes": idle?.count ?? 0])
    }

    /// One prompt to the end of its run: when each event arrived at the host and what it carried, the engine's CPU and
    /// memory, and (offline) when the provider had the request and wrote its answer.
    @discardableResult
    func turn(_ thread: Thread, scenario: String, rep: Int, order: Int, text: String, extra: [String: Any] = [:],
              timeout: Duration = .seconds(600), check: (String, NativeThreadSnapshot) -> Bool?) async throws -> [String: Any] {
        let launch = try #require(probe.launch(thread.session))
        let (ready, _) = try await until("idle before \(scenario)", thread) { Self.bootstrapped($0) && !$0.running }
        let before = Proc.sample(launch.pid)
        let mark = probe.count(thread.session)
        let sentWall = Date().timeIntervalSince1970 * 1000
        let sent = ContinuousClock.now
        let result = try await host.server.nativeThread(agentID: thread.id, request: .send(
            expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(), text: text, delivery: .followUp))
        if case .failure(let code, let message) = result { throw BenchFailure("\(thread.engine.rawValue) \(scenario): send refused: \(code) \(message)") }
        // The run's end, as the host read it; then the snapshot that shows it over.
        let deadline = ContinuousClock.now + timeout
        while probe.events(thread.session, from: mark).contains(where: { $0.kind == .agentEnd && !$0.willRetry }) == false {
            guard ContinuousClock.now < deadline else { throw BenchFailure("\(thread.engine.rawValue) \(scenario): no agent_end") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let (settled, settledAt) = try await until("settled after \(scenario)", thread) { !$0.running && $0.provisional.isEmpty }
        let snapshotStarted = ContinuousClock.now
        _ = try await snapshot(thread)
        let snapshotMs = ms(.now - snapshotStarted)
        let after = Proc.sample(launch.pid)
        let events = probe.events(thread.session, from: mark)
        let reply = Self.lastAssistantText(settled)
        var row = Turn.measure(events, sent: sent)
        row.merge(extra) { $1 }
        let fields: [String: Any] = ["kind": "turn", "scenario": scenario, "harness": thread.engine.rawValue, "rep": rep,
                                     "order": order, "sent_epoch_ms": sentWall, "settled_ms": ms(settledAt - sent),
                                     "snapshot_ms": snapshotMs, "pass": check(reply, settled) ?? NSNull(), "reply_chars": reply.count]
        row.merge(fields) { $1 }
        if let before, let after {
            row["cpu_ms"] = Double(after.cpuNanos - before.cpuNanos) / 1e6
            row["rss_mb"] = Double(after.resident) / 1_048_576
            row["footprint_mb"] = Double(after.footprint) / 1_048_576
        }
        if let providerLog { row.merge(ProviderLog.match(providerLog, events: events, sent: sent, sentWall: sentWall)) { $1 } }
        row = row.filter { !$0.key.hasPrefix("_") }
        write(row)
        return row
    }

    /// A thread with a large history, resumed: one big message builds it, then each rep stops the engine, starts it
    /// again on the same session (as reopening a thread after a relaunch does) and asks about it.
    func context() async throws {
        let (code, answers) = Prompts.contextModule()
        for engine in Self.engines {
            let cwd = project.appendingPathComponent("context-\(engine.rawValue)", isDirectory: true)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            let (thread, _) = try await start(engine, cwd: cwd)
            _ = try await until("bootstrap", thread, Self.bootstrapped)
            try await turn(thread, scenario: "context-setup", rep: 0, order: 0, text: Prompts.setup(code),
                           extra: ["prompt_bytes": Prompts.setup(code).utf8.count]) { text, _ in text.lowercased().contains("ok") }
            contextThreads.withValue { $0[engine] = thread }
        }
        for rep in 0..<Self.contextReps {
            try await quiet()
            for (order, engine) in (rep % 2 == 0 ? Self.engines : Self.engines.reversed()).enumerated() {
                guard let old = contextThreads.withValue({ $0[engine] }) else { continue }
                let thread = try await restart(old)
                let launch = try #require(probe.launch(thread.thread.session))
                let (snap, usable) = try await until("resumed history", thread.thread, timeout: .seconds(120)) {
                    Self.bootstrapped($0) && !$0.messages.isEmpty
                }
                let idle = Proc.sample(launch.pid)
                write(["kind": "start", "scenario": "resume", "harness": engine.rawValue, "rep": rep, "order": order,
                       "usable_ms": ms(usable - thread.started), "spawn_ms": ms(launch.at - thread.started),
                       "history_items": snap.messages.count,
                       "context_tokens": snap.context.map { $0.tokens as Any } ?? NSNull(),
                       "rss_mb": idle.map { Double($0.resident) / 1_048_576 } ?? NSNull(),
                       "footprint_mb": idle.map { Double($0.footprint) / 1_048_576 } ?? NSNull()])
                let index = (rep * 389 + 211) % answers.count
                try await turn(thread.thread, scenario: "context", rep: rep, order: order, text: Prompts.question(index)) { text, _ in
                    // The offline provider answers with fixed words, so only a model's answer is checked.
                    Self.real ? text.contains(String(answers[index])) : nil
                }
                contextThreads.withValue { $0[engine] = thread.thread }
            }
        }
    }

    let contextThreads = Locked<[AgentEngine: Thread]>([:])

    /// Stops a thread's engine (Shepherd's Stop) and starts it again on its session.
    @MainActor
    func restart(_ thread: Thread) async throws -> (thread: Thread, started: ContinuousClock.Instant) {
        let pid = probe.launch(thread.session)?.pid
        host.server.killSession(thread.session)
        let deadline = ContinuousClock.now + .seconds(20)
        while let pid, kill(pid, 0) == 0 || errno != ESRCH {
            guard ContinuousClock.now < deadline else { throw BenchFailure("\(thread.engine.rawValue): engine did not stop") }
            try await Task.sleep(for: .milliseconds(10))
        }
        while ContinuousClock.now < deadline {
            let agent = try #require(host.server.state.agents.first { $0.id == thread.id })
            let started = ContinuousClock.now
            if try await host.server.respawnAgent(AgentSpawn(agent: agent, cwd: thread.cwd.path, settings: AgentLaunchSettings())) != nil {
                return (try self.thread(thread.id, engine: thread.engine, cwd: thread.cwd), started)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw BenchFailure("\(thread.engine.rawValue): could not respawn")
    }

    /// Deletes a thread and waits for its engine to exit, so the next start never shares the Mac (or the host's queues)
    /// with the last one's shutdown: pi takes about a second to exit, and a start right after it pays for that.
    func retire(_ thread: Thread) async throws {
        let pid = probe.launch(thread.session)?.pid
        try await host.server.deleteAgent(thread.id)
        let deadline = ContinuousClock.now + .seconds(15)
        while let pid, kill(pid, 0) == 0 || errno != ESRCH, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(250))
    }

    // MARK: - Evals

    /// Fixed coding tasks (`scripts/bench/evals/tasks.json`), each in a fresh folder and thread on each harness,
    /// checked by the task's own command once the run is over.
    func evals() async throws {
        let data = try Data(contentsOf: Self.repository.appendingPathComponent("scripts/bench/evals/tasks.json"))
        let tasks = try JSONDecoder().decode([EvalTask].self, from: data)
        let rounds = Self.env["KP_BENCH_EVAL_ROUNDS"].flatMap(Int.init) ?? 1
        for round in 0..<rounds {
            for (index, task) in tasks.enumerated() {
                for (order, engine) in ((index + round) % 2 == 0 ? Self.engines : Self.engines.reversed()).enumerated() {
                    let cwd = project.appendingPathComponent("eval-\(round)-\(task.id)-\(engine.rawValue)", isDirectory: true)
                    for (path, content) in task.files {
                        let url = cwd.appendingPathComponent(path)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try content.write(to: url, atomically: true, encoding: .utf8)
                    }
                    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
                    let (thread, _) = try await start(engine, cwd: cwd)
                    _ = try await until("bootstrap", thread, Self.bootstrapped)
                    do {
                        try await turn(thread, scenario: "eval", rep: round, order: order, text: task.prompt + Prompts.evalSuffix,
                                       extra: ["task": task.id]) { _, _ in Self.check(task.check, in: cwd) }
                    } catch {
                        write(["kind": "turn", "scenario": "eval", "task": task.id, "harness": engine.rawValue, "rep": round,
                               "pass": false, "error": String(describing: error)])
                    }
                    try await retire(thread)
                }
            }
        }
    }

    struct EvalTask: Decodable {
        let id: String
        let prompt: String
        let files: [String: String]
        let check: String
    }

    static func check(_ command: String, in cwd: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = cwd
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    // MARK: - Fixtures

    /// The multi-tool scenario's folder: two sources to read and the note it edits.
    func fixture(rep: Int, engine: AgentEngine) throws -> URL {
        let cwd = project.appendingPathComponent("rep-\(rep)-\(engine.rawValue)", isDirectory: true)
        let src = cwd.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Prompts.alpha.write(to: src.appendingPathComponent("alpha.py"), atomically: true, encoding: .utf8)
        try Prompts.beta.write(to: src.appendingPathComponent("beta.py"), atomically: true, encoding: .utf8)
        try "# Notes\n\nstatus: TODO\n".write(to: cwd.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        return cwd
    }

    static func lastAssistantText(_ s: NativeThreadSnapshot) -> String {
        (s.messages + s.provisional).last { $0.role == "assistant" && !$0.blocks.isEmpty }?
            .blocks.filter { $0.kind == .text }.map(\.text).joined() ?? ""
    }
}

struct BenchFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

// MARK: - The host's view of each event

/// What `SessionServer.rpcProbe` reports, kept per session: each launch, and each event with when it arrived and when
/// the thread's state had taken it.
final class Probe: @unchecked Sendable {
    enum Kind: String { case agentStart, agentEnd, turnStart, textDelta, thinkingDelta, toolcallDelta, otherDelta,
                             assistantEnd, toolStart, toolEnd, other }
    struct Event {
        let kind: Kind
        let arrived: ContinuousClock.Instant
        let handled: ContinuousClock.Instant
        var willRetry = false
        var usage: RPCUsage?
        var model: String?
        var stopReason: String?
        var error: String?
    }
    struct Launch {
        let pid: pid_t
        let params: CreateSessionParams
        let at: ContinuousClock.Instant
    }
    private let lock = NSLock()
    private var log: [SessionID: [Event]] = [:]
    private var launches: [SessionID: Launch] = [:]

    var hook: SessionServer.RPCProbe {
        SessionServer.RPCProbe(launched: { [self] sid, pid, params in
            let at = ContinuousClock.now
            lock.withLock { launches[sid] = Launch(pid: pid, params: params, at: at) }
        }, event: { [self] sid, event, arrived, handled in
            var entry = Event(kind: .other, arrived: arrived, handled: handled)
            switch event {
            case .agentStart: entry = Event(kind: .agentStart, arrived: arrived, handled: handled)
            case .agentEnd(_, let willRetry): entry = Event(kind: .agentEnd, arrived: arrived, handled: handled, willRetry: willRetry)
            case .turnStart: entry = Event(kind: .turnStart, arrived: arrived, handled: handled)
            case .messageUpdate(let delta):
                let kind: Kind = switch delta.type {
                case "text_delta": .textDelta
                case "thinking_delta": .thinkingDelta
                case "toolcall_delta", "toolcall_start": .toolcallDelta
                default: .otherDelta
                }
                entry = Event(kind: kind, arrived: arrived, handled: handled)
            case .messageEnd(let message) where message.role == "assistant":
                entry = Event(kind: .assistantEnd, arrived: arrived, handled: handled, usage: message.usage, model: message.model,
                              stopReason: message.stopReason, error: message.errorMessage)
            case .toolExecutionStart: entry = Event(kind: .toolStart, arrived: arrived, handled: handled)
            case .toolExecutionEnd: entry = Event(kind: .toolEnd, arrived: arrived, handled: handled)
            default: break
            }
            lock.withLock { log[sid, default: []].append(entry) }
        })
    }

    func launch(_ sid: SessionID) -> Launch? { lock.withLock { launches[sid] } }
    func count(_ sid: SessionID) -> Int { lock.withLock { log[sid]?.count ?? 0 } }
    func events(_ sid: SessionID, from start: Int) -> [Event] {
        lock.withLock { Array((log[sid] ?? []).dropFirst(start)) }
    }
}

/// One run's numbers from the events the host read, from the moment the prompt was sent.
enum Turn {
    static func measure(_ events: [Probe.Event], sent: ContinuousClock.Instant) -> [String: Any] {
        let end = events.first { $0.kind == .agentEnd && !$0.willRetry }
        let deltas: Set<Probe.Kind> = [.textDelta, .thinkingDelta, .toolcallDelta, .otherDelta]
        let firstText = events.first { $0.kind == .textDelta }
        let firstDelta = events.first { deltas.contains($0.kind) }
        // Each model request: from what started it (the send, or the last tool's end or the last reply's end) to its first
        // streamed delta (waiting on the model) and on to its message_end (streaming).
        var wait = 0.0, stream = 0.0, firstWait: Double?
        var requestStart = sent
        var firstOfRequest: ContinuousClock.Instant?
        var requests = 0
        var toolIntervals: [(ContinuousClock.Instant, ContinuousClock.Instant)] = []
        var openTools: [ContinuousClock.Instant] = []
        var input = 0.0, output = 0.0, cacheRead = 0.0, model: String?, errors: [String] = []
        var assistantEnds: [ContinuousClock.Instant] = []
        var firstDeltas: [ContinuousClock.Instant] = []
        for event in events {
            if event.kind == .agentEnd && !event.willRetry { break }
            switch event.kind {
            case .textDelta, .thinkingDelta, .toolcallDelta, .otherDelta:
                if firstOfRequest == nil { firstOfRequest = event.arrived }
            case .assistantEnd:
                requests += 1
                let first = firstOfRequest ?? event.arrived
                let waited = ms(first - requestStart)
                if firstWait == nil { firstWait = waited }
                wait += waited
                stream += ms(event.arrived - first)
                assistantEnds.append(event.arrived)
                firstDeltas.append(first)
                firstOfRequest = nil
                requestStart = event.arrived
                input += event.usage?.input ?? 0
                output += event.usage?.output ?? 0
                cacheRead += event.usage?.cacheRead ?? 0
                model = event.model ?? model
                if event.stopReason == "error" { errors.append(event.error ?? "error") }
            case .toolStart:
                openTools.append(event.arrived)
            case .toolEnd:
                if !openTools.isEmpty { toolIntervals.append((openTools.removeFirst(), event.arrived)) }
                requestStart = max(requestStart, event.arrived)
            default: break
            }
        }
        // Tools may run side by side: the time any was running.
        var toolMs = 0.0
        var cursor: ContinuousClock.Instant?
        for (start, stop) in toolIntervals.sorted(by: { $0.0 < $1.0 }) {
            let from = max(start, cursor ?? start)
            if stop > from { toolMs += ms(stop - from) }
            cursor = max(cursor ?? stop, stop)
        }
        let within = events.prefix { !($0.kind == .agentEnd && !$0.willRetry) }
        let host = within.map { ms($0.handled - $0.arrived) }
        let total = end.map { ms($0.arrived - sent) }
        var row: [String: Any] = [
            "total_ms": total ?? NSNull(),
            "text_deltas": events.filter { $0.kind == .textDelta }.count,
            "last_text_ms": events.last { $0.kind == .textDelta }.map { ms($0.arrived - sent) } ?? NSNull(),
            "ttft_ms": firstText.map { ms($0.arrived - sent) } ?? NSNull(),
            "first_text_state_ms": firstText.map { ms($0.handled - sent) } ?? NSNull(),
            "first_delta_ms": firstDelta.map { ms($0.arrived - sent) } ?? NSNull(),
            "first_wait_ms": firstWait ?? NSNull(),
            "wait_ms": wait, "stream_ms": stream, "tool_ms": toolMs,
            "requests": requests, "tool_calls": events.filter { $0.kind == .toolStart }.count,
            "events": within.count, "host_ms": host.reduce(0, +), "host_max_ms": host.max() ?? 0,
            "input_tokens": input, "output_tokens": output, "cache_read_tokens": cacheRead,
            "model": model ?? NSNull(), "errors": errors,
        ]
        if let total { row["harness_gap_ms"] = total - wait - stream - toolMs }
        row["_ends"] = assistantEnds.map { ms($0 - sent) }
        row["_firsts"] = firstDeltas.map { ms($0 - sent) }
        return row
    }
}

/// The offline provider's log, matched to a run: each model request's arrival and its answer's first and last bytes,
/// against when the host saw the prompt go out and the reply's first delta and end.
enum ProviderLog {
    static func match(_ url: URL, events: [Probe.Event], sent: ContinuousClock.Instant, sentWall: Double) -> [String: Any] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        let requests = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { ($0["received"] as? Double ?? 0) >= sentWall }
        let turns = Turn.measure(events, sent: sent)
        let total = turns["total_ms"] as? Double ?? .infinity
        let window = requests.filter { ($0["received"] as! Double) - sentWall <= total }
        let model = window.filter { $0["kind"] as? String != "title" }
        guard let first = model.first else { return ["provider_requests": 0] }
        let ends = turns["_ends"] as? [Double] ?? [], firsts = turns["_firsts"] as? [Double] ?? []
        func at(_ key: String, _ request: [String: Any]) -> Double { (request[key] as? Double ?? .nan) - sentWall }
        var row: [String: Any] = [
            "provider_requests": model.count, "provider_title_requests": window.count - model.count,
            "provider_bytes_in_first": first["bytesIn"] ?? NSNull(),
            "provider_bytes_in_last": model.last?["bytesIn"] ?? NSNull(),
            // The prompt's way out: from the send to the request reaching the provider (prompt handling, history encoding).
            "provider_pre_ms": at("received", first),
            "provider_model_ms": model.reduce(0) { $0 + (($1["last"] as? Double ?? 0) - ($1["received"] as? Double ?? 0)) },
        ]
        if let firstDelta = firsts.first { row["provider_to_first_delta_ms"] = firstDelta - at("first", first) }
        if let end = ends.first { row["provider_to_end_ms"] = end - at("last", first) }
        // Between requests: from one answer's last byte to the next request's arrival (tool runs included).
        var between = 0.0
        for (a, b) in zip(model, model.dropFirst()) { between += at("received", b) - at("last", a) }
        row["provider_between_ms"] = between
        return row
    }
}

// MARK: - Processes

enum Proc {
    struct Sample {
        let cpuNanos: UInt64
        let resident: UInt64
        let footprint: UInt64
        let name: String
        let count: Int
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// The engine (`pid`, or the program a launch shell left running there) and its child processes now.
    static func sample(_ pid: pid_t) -> Sample? {
        var all = [pid]
        var index = 0
        while index < all.count {
            all += children(all[index])
            index += 1
        }
        var cpu: UInt64 = 0, resident: UInt64 = 0, footprint: UInt64 = 0, counted = 0
        for process in all {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V4, $0) }
            }
            guard status == 0 else { continue }
            counted += 1
            cpu += (info.ri_user_time + info.ri_system_time) * UInt64(timebase.numer) / UInt64(timebase.denom)
            resident += info.ri_resident_size
            footprint += info.ri_phys_footprint
        }
        guard counted > 0 else { return nil }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, 256)
        return Sample(cpuNanos: cpu, resident: resident, footprint: footprint, name: String(cString: name), count: counted)
    }

    static func children(_ pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        return count > 0 ? Array(buffer.prefix(Int(count))) : []
    }
}

/// The engine's own start, outside the host: the same command and environment the host launched, timed from spawn to
/// its answer to `get_state`.
enum RawStart {
    static func measure(_ params: CreateSessionParams, session: String) throws -> Double {
        let fresh = UUID().uuidString.lowercased()
        // Only the session flag: Kestrel's instructions file is named for the session too, and must stay found.
        let flag = "--session-id " + PiLaunch.quoted(session)
        let command = params.command.contains(where: { $0.contains(flag) })
            ? params.command.map { $0.replacingOccurrences(of: flag, with: "--session-id " + PiLaunch.quoted(fresh)) }
            : params.command.map { $0.replacingOccurrences(of: session, with: fresh) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = ProcessInfo.processInfo.environment.merging(params.env ?? [:]) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: params.cwd)
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let errors = Pipe()
        process.standardError = errors
        let started = ContinuousClock.now
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        input.fileHandleForWriting.write(Data((#"{"id":"bench-state","type":"get_state"}"# + "\n").utf8))
        var buffer = Data()
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer += chunk
            for line in buffer.split(separator: UInt8(ascii: "\n")) where line.range(of: Data("\"bench-state\"".utf8)) != nil {
                return ms(.now - started)
            }
        }
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile().prefix(300), as: UTF8.self)
        throw BenchFailure("no get_state answer; stderr: " + said)
    }
}

// MARK: - Prompts

enum Prompts {
    static let trivial = "[bench:trivial] Reply with exactly the word ok and nothing else. Do not use tools."
    static let long = "[bench:long] Without using any tools, write a detailed explanation of about 1,200 words of how TCP congestion "
        + "control works: slow start, congestion avoidance, fast retransmit and fast recovery, then CUBIC and BBR. Plain prose "
        + "paragraphs, no headings, no code."
    static let tools = "[bench:tools] In this folder: read src/alpha.py, src/beta.py and notes.md, then run `ls -la src && wc -l src/*.py` "
        + "in the shell, then edit notes.md to replace `status: TODO` with `status: DONE`. Use your tools for each step, "
        + "then reply with just: done"
    static let evalSuffix = "\n\nWork in the current folder with your tools. Don't ask questions; when you're finished, reply with one short line."

    static let alpha = (1...40).map { "def alpha_\($0)(x):\n    \"\"\"Scale x for row \($0).\"\"\"\n    return x * \($0 % 7 + 2)\n" }
        .joined(separator: "\n")
    static let beta = (1...40).map { "def beta_\($0)(x, y):\n    \"\"\"Combine x and y for row \($0).\"\"\"\n    return x + y * \($0 % 5 + 1)\n" }
        .joined(separator: "\n")

    /// About 50k tokens of Python whose functions each return a different value for x = 2, and those values.
    static func contextModule() -> (String, [Int]) {
        var lines: [String] = [], answers: [Int] = []
        for i in 0..<2000 {
            let a = (i * 7) % 13 + 2, b = (i * 31) % 97
            lines.append("def fn_\(String(format: "%04d", i))(x):\n    # ledger helper \(i): scales the row value and adds its offset\n    return x * \(a) + \(b)\n")
            answers.append(2 * a + b)
        }
        return (lines.joined(separator: "\n"), answers)
    }

    static func setup(_ code: String) -> String {
        "[bench:setup] Here is a Python module I'll ask about later. Don't use tools. Reply with just: ok\n\n```python\n" + code + "\n```"
    }

    static func question(_ index: Int) -> String {
        "[bench:question] In the module I sent earlier in this conversation, what does fn_\(String(format: "%04d", index)) return "
            + "for x = 2? Don't use tools; answer from the conversation. Reply with just the number."
    }
}
