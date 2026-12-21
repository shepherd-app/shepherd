import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Threads of different harnesses reach each other with agent_send, agent_read, agent_steer, agent_interrupt and agent_wait:
/// a Kestrel thread and a pi thread (with the panes extension the app loads) on one host, each the caller and each the target.
/// The host answers for a Kestrel target from the thread it serves, as pi's extension answers for a pi target.
@Suite("Thread messaging across harnesses", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct HarnessPeerTests {
    static func call(_ tool: String, _ arguments: [String: Any]) -> String {
        "call \(tool) \(String(decoding: try! JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]), as: UTF8.self))"
    }

    /// A Kestrel thread and a pi thread on the Kestrel host.
    struct Pair {
        let kestrel: KestrelHost
        let pi: RealPi
        let thread: KestrelThread

        static func launch() async throws -> Pair {
            let staged = try #require(StagedPiEngine.found)
            let engine = try #require(BundledPiEngine(contents: staged.package.deletingLastPathComponent().deletingLastPathComponent()))
            let kestrel = try await KestrelHost.launch()
            await HarnessPeerTests.servePeers(kestrel.host.server)
            let pi = try await RealPi.launch(engine: engine, extensions: [try PanesExtension.installedPath()], status: true, on: kestrel.host)
            let thread = try await kestrel.startThread()
            return Pair(kestrel: kestrel, pi: pi, thread: thread)
        }

        func stop() {
            pi.stop()
            kestrel.stop()
        }
    }

    /// What the app serves agent_send and agent_list with (`serveThreads`).
    @MainActor static func servePeers(_ server: SessionServer) {
        server.serveThreads(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false, threadsStartThreads: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
    }

    /// The text of the latest result of `tool` in a thread.
    static func result(_ snapshot: NativeThreadSnapshot, of tool: String) -> String? {
        snapshot.messages.last { $0.role == "toolResult" && $0.toolName == tool }?.blocks.map(\.text).joined()
    }

    static func texts(_ snapshot: NativeThreadSnapshot, role: String) -> [String] {
        snapshot.messages.filter { $0.role == role }.map { $0.blocks.map(\.text).joined() }
    }

    @Test func aKestrelThreadReadsSteersWaitsForInterruptsAndReportsToAPiThread() async throws {
        let pair = try await Pair.launch()
        defer { pair.stop() }
        let piID = pair.pi.agent.agent.id.rawValue
        var target = try await pair.pi.ready()
        _ = try await pair.pi.send("hello from the person", from: target)
        target = try await pair.pi.snapshot("pi's reply") { !$0.running && $0.messages.last?.blocks.last?.text == "ok" }

        var caller = try await pair.thread.ready()
        func run(_ tool: String, _ arguments: [String: Any]) async throws -> String {
            let before = caller.messages.count
            _ = try await pair.thread.send(Self.call(tool, arguments), from: caller)
            caller = try await pair.thread.settled("\(tool)'s answer") { $0.messages.count >= before + 3 && Self.result($0, of: tool) != nil }
            return try #require(Self.result(caller, of: tool))
        }

        let read = try await run("agent_read", ["agentID": piID])
        #expect(read.contains("hello from the person") && read.contains("\"role\":\"assistant\""), "\(read)")

        let steer = try await run("agent_steer", ["agentID": piID, "text": "use the new API"])
        #expect(steer.contains("steering dispatch requested"), "\(steer)")
        target = try await pair.pi.snapshot("the steer to start pi") { s in
            !s.running && Self.texts(s, role: "user").contains { $0.contains("use the new API") }
        }

        let wait = try await run("agent_wait", ["agentID": piID, "timeoutSeconds": 30])
        #expect(wait.contains("current activity settled"), "\(wait)")

        _ = try await pair.pi.send("slow please", from: target)
        _ = try await pair.pi.snapshot("pi at work") { $0.running }
        let interrupt = try await run("agent_interrupt", ["agentID": piID])
        #expect(interrupt.contains("cancellation requested"), "\(interrupt)")
        target = try await pair.pi.snapshot("pi stopped") { !$0.running && $0.messages.last?.blocks.last?.text.contains("word59") != true }

        let report = try await run("agent_send", ["agentID": piID, "text": "the deploy finished", "delivery": "report"])
        #expect(report.contains("report dispatch requested"), "\(report)")
        try await eventually("pi to keep the report as context") {
            (try? String(contentsOf: pair.pi.sessionFile, encoding: .utf8))?.contains("the deploy finished") == true
        }
    }

    @Test func aPiThreadReadsSteersWaitsForInterruptsAndReportsToAKestrelThread() async throws {
        let pair = try await Pair.launch()
        defer { pair.stop() }
        let kestrelID = pair.thread.agent.id.rawValue
        var target = try await pair.thread.ready()
        _ = try await pair.thread.send("hello from the person", from: target)
        target = try await pair.thread.settled("Kestrel's reply") { $0.messages.last?.blocks.last?.text == "ok" }

        var caller = try await pair.pi.ready()
        func run(_ tool: String, _ arguments: [String: Any]) async throws -> String {
            let before = caller.messages.count
            _ = try await pair.pi.send(Self.call(tool, arguments), from: caller)
            caller = try await pair.pi.snapshot("\(tool)'s answer") { !$0.running && $0.messages.count >= before + 3 && Self.result($0, of: tool) != nil }
            return try #require(Self.result(caller, of: tool))
        }

        let read = try await run("agent_read", ["agentID": kestrelID])
        #expect(read.contains("hello from the person") && read.contains("\"role\":\"assistant\""), "\(read)")
        let cursor = try #require((try JSONSerialization.jsonObject(with: Data(read.utf8)) as? [String: Any])?["nextCursor"] as? String)
        let none = try await run("agent_read", ["agentID": kestrelID, "after": cursor])
        #expect(none.contains("\"messages\":[]"), "reading after the last entry finds nothing new: \(none)")

        let steer = try await run("agent_steer", ["agentID": kestrelID, "text": "use the new API"])
        #expect(steer.contains("steering dispatch requested"), "\(steer)")
        target = try await pair.thread.settled("the steer to start Kestrel") { s in Self.texts(s, role: "user").contains { $0.contains("use the new API") } }

        let wait = try await run("agent_wait", ["agentID": kestrelID, "timeoutSeconds": 30])
        #expect(wait.contains("current activity settled"), "\(wait)")

        _ = try await pair.thread.send("slow please", from: target)
        _ = try await pair.thread.snapshot("Kestrel at work") { $0.running }
        let interrupt = try await run("agent_interrupt", ["agentID": kestrelID])
        #expect(interrupt.contains("cancellation requested"), "\(interrupt)")
        target = try await pair.thread.settled("Kestrel stopped") { $0.messages.last?.blocks.last?.text.contains("word59") != true }

        let report = try await run("agent_send", ["agentID": kestrelID, "text": "the deploy finished", "delivery": "report"])
        #expect(report.contains("report dispatch requested"), "\(report)")
        // Context only: no turn, nothing shown; the model reads it with the next message.
        _ = try await pair.thread.send("what happened?", from: target)
        let after = try await pair.thread.settled("the next reply") { $0.messages.last?.blocks.last?.text == "ok" && $0.messages.count > target.messages.count + 1 }
        #expect(!Self.texts(after, role: "user").contains { $0.contains("the deploy finished") }, "a report is not shown as a message")
        // Kept in the conversation the model reads, as a note of the host's.
        let files = FileManager.default.enumerator(at: pair.kestrel.engine.home, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        let kept = files.filter { $0.pathExtension == "harness-transcript" }.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        #expect(kept.contains { $0.contains("shepherd-peer-report") && $0.contains("the deploy finished") })
    }

    @Test func aKestrelThreadReachesAnotherKestrelThread() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let target = try await kestrel.startThread()
        let caller = try await kestrel.startThread()
        let ready = try await target.ready()
        _ = try await target.send("hello there", from: ready)
        _ = try await target.settled("its reply") { $0.messages.last?.blocks.last?.text == "ok" }
        _ = try await caller.send(Self.call("agent_read", ["agentID": target.agent.id.rawValue]), from: try await caller.ready())
        let read = try await caller.settled("the read") { Self.result($0, of: "agent_read") != nil && $0.messages.count >= 4 }
        #expect(Self.result(read, of: "agent_read")?.contains("hello there") == true)
    }
}
