import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// The host's goal and hooks against the Muse Code and Antigravity adapters themselves: what the adapter emits reaches
/// `KestrelFeatures` as the host routes it, and what the host sends reaches the adapter. No CLI, account or service
/// (Codex has `CodexEndToEndTests`).
@Suite("Goals and hooks on the Muse Code and Antigravity adapters", .integrationTimeLimit)
struct AdapterGoalLoopTests {
    private final class Loop: @unchecked Sendable {
        let folder: URL
        let queue = DispatchQueue(label: "adapter-loop")
        private let harness: String
        private var muse: MuseBridge?
        private var antigravity: AntigravityBridge?
        private var emitted: [Data] = []
        private var server: [[String: Any]] = []
        private var read = 0
        private var session: RPCSession!
        private(set) var features: KestrelFeatures!

        init(_ harness: String, hooks: [String: Any] = [:]) throws {
            self.harness = harness
            folder = try makeScratchDirectory("loop")
            let space = folder.appendingPathComponent("space")
            try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["hooks": hooks]).write(to: space.appendingPathComponent(".shepherd/hooks.json"))
            session = try RPCSession(params: CreateSessionParams(cwd: space.path, command: ["/bin/sh", "-c", "exec cat > sent"],
                                                                 runtime: .rpc), queue: queue)
            session.start()
            features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
                "SHEPHERD_HARNESS_ENGINE": harness, GoalExtension.environmentKey: "1", "SHEPHERD_GOALS_ENABLED": "1",
                HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
            ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
            try queue.sync {
                try open(space.path)
                features.session = session
                features.start()
            }
        }

        func stop() { queue.sync { session.shutdown() } }

        private func open(_ cwd: String) throws {
            let host: ([String: Any]) -> Void = { [unowned self] in emitted.append((try? JSONSerialization.data(withJSONObject: $0)) ?? Data()) }
            let server: ([String: Any]) -> Void = { [unowned self] in self.server.append($0) }
            if harness == "muse" {
                let config = try MuseConfiguration(environment: [
                    "SHEPHERD_MUSE_HOME": folder.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "thread",
                    "SHEPHERD_MUSE_MODEL": "spark", "SHEPHERD_MUSE_THINKING": "high",
                ], cwd: cwd)
                let bridge = try MuseBridge(configuration: config, host: host, server: server)
                try bridge.initialize()
                try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                              "grantedCapabilities": ["sessionMcp"]] as [String: Any]])
                try bridge.receiveServer(["id": 2, "result": ["session": ["sessionId": "native", "modelId": "spark"]]])
                muse = bridge
            } else {
                let config = try AntigravityConfiguration(environment: [
                    "SHEPHERD_ANTIGRAVITY_HOME": folder.path, "SHEPHERD_ANTIGRAVITY_BINARY": "/fixture/agy",
                    "SHEPHERD_ANTIGRAVITY_SESSION": "thread", "SHEPHERD_ANTIGRAVITY_MODEL": "gemini",
                ], cwd: cwd)
                let bridge = try AntigravityBridge(configuration: config, host: host, server: server)
                try bridge.initialize()
                try bridge.receiveServer(["id": try #require(self.server.last?["id"]), "result": ["protocolVersion": 1]])
                try bridge.receiveServer(["id": try #require(self.server.last?["id"]), "result": [
                    "sessionId": "native", "configOptions": [["id": "model", "type": "select", "currentValue": "gemini",
                                                              "options": [["value": "gemini", "name": "Gemini"]]]],
                ] as [String: Any]])
                antigravity = bridge
            }
        }

        private func receive(_ frame: [String: Any]) throws {
            try muse?.receiveHost(frame)
            try antigravity?.receiveHost(frame)
        }

        /// Carries what each side said to the other.
        func pump() throws {
            try queue.sync {
                while !emitted.isEmpty {
                    let event = try JSONDecoder().decode(RPCEvent.self, from: emitted.removeFirst())
                    if case .harnessRequest(let kind, let id, let fields) = event { features.handle(kind: kind, id: id, fields: fields) }
                    else { features.observe(event) }
                }
                let sent = (try? Data(contentsOf: folder.appendingPathComponent("space/sent"))) ?? Data()
                let lines = sent.split(separator: 10, omittingEmptySubsequences: false).dropLast()
                for line in lines.dropFirst(read) {
                    read += 1
                    if let frame = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { try receive(frame) }
                }
            }
        }

        func until(_ what: String, _ condition: @escaping (Loop) -> Bool) async throws {
            try await eventually(what) {
                try self.pump()
                return condition(self)
            }
        }

        /// Once the host's gates reached the adapter, which its one pipe to a real one puts ahead of any prompt.
        func ready() async throws {
            try await until("the gates to reach the adapter") { loop in
                loop.queue.sync { String(decoding: (try? Data(contentsOf: loop.folder.appendingPathComponent("space/sent"))) ?? Data(),
                                         as: UTF8.self).contains("set_input_gate") }
            }
            try pump()
        }

        /// Everything the host has sent the adapter.
        var sent: [[String: Any]] {
            queue.sync {
                ((try? Data(contentsOf: folder.appendingPathComponent("space/sent"))) ?? Data()).split(separator: 10)
                    .compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            }
        }

        // MARK: The harness's side

        /// What each turn was sent, oldest first.
        var turns: [String] {
            queue.sync {
                server.filter { ["turn/start", "session/prompt"].contains($0["method"] as? String ?? "") }.map { frame in
                    let params = frame["params"] as? [String: Any] ?? [:]
                    let parts = (params["input"] ?? params["prompt"]) as? [[String: Any]] ?? []
                    return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
            }
        }

        /// Ends the turn last sent, having opened it where the harness says so.
        func finishTurn(failed: Bool = false, carry: Bool = true) throws {
            try queue.sync {
                if let muse {
                    let turn = "t\(server.filter { $0["method"] as? String == "turn/start" }.count)"
                    try muse.receiveServer(["method": "turn/started", "params": ["sessionId": "native", "turnId": turn]])
                    try muse.receiveServer(["method": "turn/completed", "params": [
                        "sessionId": "native", "turnId": turn, "terminal": failed ? "failed" : "completed",
                    ]])
                } else if let antigravity {
                    let prompt = server.last { $0["method"] as? String == "session/prompt" }
                    try antigravity.receiveServer(["id": try #require(prompt?["id"]),
                                                   "result": ["stopReason": failed ? "refusal" : "end_turn"]])
                }
            }
            if carry { try pump() }
        }

        // MARK: The thread's side

        func say(_ text: String) throws {
            try queue.sync { try receive(["type": "prompt", "id": text, "message": text, "streamingBehavior": "followUp"]) }
        }

        func press(_ command: String) throws { try queue.sync { try receive(["type": command, "id": command]) } }

        var goal: NativeGoalState? {
            queue.sync { KestrelGoal.read(KestrelGoal.file(stateDirectory: folder, sessionID: "test"))?.state }
        }

        func setGoal(_ text: String) throws {
            queue.sync { _ = features.goal?.command(#"/shepherd-goal {"action":"set","text":"\#(text)"}"#) }
            try pump()
        }
    }

    /// Stop doesn't end the host's hook command, so what it says can arrive with the next run under way.
    @Test(arguments: [("PreToolUse", "tool_gate", false), ("PreToolUse", "tool_gate", true),
                      ("PostToolUse", "tool_result", false), ("PostToolUse", "tool_result", true)])
    func aToolHooksStopEndsOnlyItsOwnRun(_ event: String, _ kind: String, _ over: Bool) async throws {
        let command = #"while [ ! -f go ]; do sleep 0.05; done; echo '{"continue":false,"hookSpecificOutput":{"additionalContext":"late"}}'"#
        let loop = try Loop("muse", hooks: [event: [["hooks": [["type": "command", "command": command]]]]])
        defer { loop.stop() }
        try await loop.ready()
        loop.queue.sync {
            loop.features.handle(kind: kind, id: "gate", fields: .object(["toolName": .string("bash"), "toolCallId": .string("call")]))
            if over {
                loop.features.observe(.agentSettled)
                loop.features.observe(.agentStart)
            }
        }
        FileManager.default.createFile(atPath: loop.folder.appendingPathComponent("space/go").path, contents: nil)
        try await loop.until("the hook's answer") { $0.sent.contains { $0["type"] as? String == "\(kind)_response" } }
        // Behind whatever the answer sent with it.
        loop.queue.sync { loop.features.send("marker", [:]) }
        try await loop.until("the marker") { $0.sent.contains { $0["type"] as? String == "marker" } }
        #expect(loop.sent.contains { $0["type"] as? String == "abort" } == !over)
        let rows = loop.sent.filter { $0["type"] as? String == "custom_message" }
        #expect(rows.allSatisfy { ($0["deliverAs"] as? String == "context") == over })
        #expect(rows.isEmpty == false)
    }

    /// A thread handed over by a build whose adapter hooked no tools has no hook around them, and says so once.
    @Test(arguments: ["muse", "codex"])
    func anAdoptedThreadWithNoToolHookSaysSoOnce(_ harness: String) async throws {
        let loop = try Loop(harness, hooks: ["PreToolUse": [["hooks": [["type": "command", "command": "true"]]]]])
        defer { loop.stop() }
        try await loop.ready()
        var saved = loop.queue.sync { loop.features.handoff }
        #expect(saved.toolGated == true)
        saved.toolGated = nil
        func notices() -> Int { loop.sent.filter { ($0["content"] as? String)?.contains("until it is restarted") == true }.count }
        loop.queue.sync { loop.features.adopt(saved) }
        #expect(loop.queue.sync { loop.features.holds } == [.input, .settle])
        try await loop.until("the notice") { _ in notices() == 1 }

        let next = loop.queue.sync { loop.features.handoff }
        #expect(next.toolGated == false)
        loop.queue.sync { loop.features.adopt(next) }
        loop.queue.sync { loop.features.send("marker", [:]) }
        try await loop.until("the marker") { $0.sent.contains { $0["type"] as? String == "marker" } }
        #expect(notices() == 1)
        #expect(loop.queue.sync { loop.features.holds } == [.input, .settle])
    }

    /// With no hooks around tools listed, such a thread is missing nothing.
    @Test(arguments: ["muse", "codex"])
    func anAdoptedThreadWithNoHooksSaysNothing(_ harness: String) async throws {
        let loop = try Loop(harness, hooks: ["Notification": [["hooks": [["type": "command", "command": "true"]]]]])
        defer { loop.stop() }
        try await loop.ready()
        let looked = Locked(false)
        loop.queue.sync { loop.features.hooks?.toolsNeedRestart { looked.withValue { $0 = true } } }
        try await eventually("the hooks to be read") { looked.current }
        loop.queue.sync { loop.features.send("marker", [:]) }
        try await loop.until("the marker") { $0.sent.contains { $0["type"] as? String == "marker" } }
        #expect(!loop.sent.contains { ($0["content"] as? String)?.contains("until it is restarted") == true })
    }

    @Test(arguments: ["muse", "antigravity"])
    func aGoalRunsAnotherPassAndFinishes(_ harness: String) async throws {
        let loop = try Loop(harness)
        defer { loop.stop() }
        try await loop.ready()
        try loop.setGoal("keep cedar tidy")
        try await loop.until("the goal's first turn") { $0.turns.count == 1 }
        try loop.finishTurn()
        try await loop.until("another pass") { $0.turns.count == 2 }
        #expect(loop.turns.last?.contains("Continue work on the entire current goal") == true)
        loop.queue.sync {
            _ = loop.features.goal?.callTool("goal_finish", arguments: .object(["outcome": .string("met"), "summary": .string("done")]))
        }
        try loop.finishTurn()
        try await loop.until("the goal met") { $0.goal == .met }
        #expect(loop.turns.count == 2)
    }

    @Test(arguments: ["muse", "antigravity"])
    func aGoalPausesAfterAFailedTurnAndAfterStop(_ harness: String) async throws {
        for stopped in [false, true] {
            let loop = try Loop(harness)
            defer { loop.stop() }
            try await loop.ready()
            try loop.setGoal("keep cedar tidy")
            try await loop.until("the goal's first turn") { $0.turns.count == 1 }
            if stopped {
                // Stop pressed while the run's end waits on the host's answer.
                try loop.finishTurn(carry: false)
                try loop.press("abort")
                try await loop.until("Stop to reach the goal") { $0.goal == .needsYou }
                #expect(loop.turns.count == 1)
            } else {
                try loop.finishTurn(failed: true)
                try await loop.until("the failed turn to stop the goal") { $0.goal == .needsYou }
                #expect(loop.turns.count == 1)
            }
        }
    }

    @Test(arguments: ["muse", "antigravity"])
    func messageAndStopHooksDecide(_ harness: String) async throws {
        func command(_ line: String) -> [[String: Any]] { [["hooks": [["type": "command", "command": line]]]] }
        let loop = try Loop(harness, hooks: [
            "UserPromptSubmit": command("if grep -q forbidden; then echo cedar says wait >&2; exit 2; fi"),
            "Stop": command("if [ ! -f sent-back ]; then touch sent-back; echo run the checks >&2; exit 2; fi"),
        ])
        defer { loop.stop() }
        try await loop.ready()
        try loop.say("forbidden words")
        try loop.say("Hello")
        try await loop.until("the allowed message's turn") { !$0.turns.isEmpty }
        #expect(loop.turns.count == 1 && loop.turns.first?.contains("forbidden") == false)
        try loop.finishTurn()
        try await loop.until("the Stop hook to send it on") { $0.turns.count == 2 }
        #expect(loop.turns.last?.contains("run the checks") == true)
    }
}
