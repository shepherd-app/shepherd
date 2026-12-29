import CoreGraphics
import Foundation
import ImageIO
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// `RPCThreadState` fed recorded pi events. The thread needs an `RPCSession` (it bootstraps
/// state, history, and stats from pi), so the stub answers those requests while the test injects
/// events directly — the exact projection rules without scripting every scenario into the stub.
@Suite("Thread projection from pi events", .integrationTimeLimit)
struct ThreadEventTests {
    final class Thread: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.thread")
        let session: RPCSession
        let state: RPCThreadState
        let dir: URL

        init(bootstrap: Bool = true, env: [String: String]? = nil, readCache: ThreadReadCache = .shared,
             originStore: ThreadOriginStore? = nil) throws {
            dir = try makeScratchDirectory("thread")
            session = try RPCSession(params: CreateSessionParams(cwd: dir.path, command: StubPi.command, env: env, runtime: .rpc), queue: queue, workBudget: readCache)
            state = RPCThreadState(session: session, queue: queue, originStore: originStore, readCache: readCache)
            session.onEvent = { [weak state] event in state?.handle(event) }
            session.start()
            if bootstrap { queue.async { self.state.bootstrap() } }
        }

        func stop() {
            queue.sync { session.shutdown() }
            try? FileManager.default.removeItem(at: dir)
        }

        /// Hand recorded pi events to the thread, in order, as the session would.
        func feed(_ records: String...) async throws {
            let events = try records.map { try JSONDecoder().decode(RPCEvent.self, from: Data($0.utf8)) }
            await withCheckedContinuation { continuation in
                queue.async {
                    events.forEach(self.state.handle)
                    continuation.resume()
                }
            }
        }

        func request(_ request: NativeThreadRequest) async -> NativeThreadResult {
            await withCheckedContinuation { continuation in
                queue.async { self.state.handle(request) { continuation.resume(returning: $0) } }
            }
        }

        func snapshot() async throws -> NativeThreadSnapshot {
            let result = await request(.snapshot())
            return try #require(result.snapshotValue, "expected a snapshot, got \(result)")
        }

        /// Hand one recorded event to the thread and take a snapshot in the same queue turn, so
        /// nothing the event scheduled on the queue (a dialog's expiry) can run in between.
        func feedThenSnapshot(_ record: String) async throws -> NativeThreadSnapshot {
            let event = try JSONDecoder().decode(RPCEvent.self, from: Data(record.utf8))
            let result = await withCheckedContinuation { continuation in
                queue.async {
                    self.state.handle(event)
                    self.state.handle(.snapshot()) { continuation.resume(returning: $0) }
                }
            }
            return try #require(result.snapshotValue, "expected a snapshot, got \(result)")
        }

        /// Once no fold or read is due or in flight and no history check is outstanding: history is then what pi saved, with
        /// no duplicate of a reply the stub had already saved when its event was fed.
        func historySettled() async throws {
            try await eventually("the history work to settle") { queue.sync { !state.historyWorkPending } }
        }

        /// Once pi's state, history, stats, and commands have all landed.
        func ready() async throws -> NativeThreadSnapshot {
            var latest: NativeThreadSnapshot?
            try await eventually("the bootstrap to land") {
                latest = await request(.snapshot()).snapshotValue
                return latest.map { !$0.piSessionID.isEmpty && $0.messages.count == 2 && $0.stats != nil && $0.commands != nil } ?? false
            }
            return try #require(latest)
        }
    }

    @Test(arguments: [false, true]) func delayedMuseLevelsPublishAfterStateArrivesFirst(pending: Bool) async throws {
        let gate = "release-muse-levels"
        var env = [
            "STUB_PI_MODEL": #"{"provider":"muse","id":"opus"}"#,
            "STUB_PI_THINKING_LEVELS": "off,low,high",
            "STUB_PI_THINKING_LEVELS_GATE": gate,
            "STUB_PI_LOG": "thinking-refresh.jsonl",
        ]
        if pending {
            env["STUB_PI_STATE_THINKING_LEVELS"] = "[]"
            env["STUB_PI_LEVELS_PENDING"] = "1"
        }
        let t = try Thread(bootstrap: false, env: env)
        defer { t.stop() }

        t.queue.async { t.state.refreshState(timeout: 20, acceptLateResponse: true) }
        try await eventually("Muse get_state to arrive before its delayed levels") {
            t.queue.sync { t.state.model == "muse/opus" && t.state.piSessionID == "stub-session" }
        }
        let afterState = t.queue.sync { (t.state.thinkingLevels, t.state.revision) }
        #expect(afterState.0 == (pending ? [] : nil))
        let input = try String(contentsOf: t.dir.appendingPathComponent("thinking-refresh.jsonl"), encoding: .utf8)
            .split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        #expect(input.prefix(2).compactMap { $0["type"] as? String } == ["get_available_thinking_levels", "get_state"])

        FileManager.default.createFile(atPath: t.dir.appendingPathComponent(gate).path, contents: nil)
        try await eventually("the delayed thinking-level reply to be sent") {
            FileManager.default.fileExists(atPath: t.dir.appendingPathComponent(gate + ".replied").path)
        }
        let fence = await withCheckedContinuation { continuation in
            t.queue.async { t.session.request(.getState) { continuation.resume(returning: $0) } }
        }
        #expect(try fence.get().success)
        let afterLevels = t.queue.sync { (t.state.thinkingLevels, t.state.revision) }
        #expect(afterLevels.0 == ["off", "low", "high"])
        let picker = NativeThinkingLevel.live(NativeThinkingLevel.levels(afterLevels.0), engine: .muse,
                                              catalog: ["off", "low", "high"])
        #expect(picker.map(\.id) == ["off", "low", "high"])
        #expect(afterLevels.1 > afterState.1, "a changed late response commits its published levels")
    }

    @Test(arguments: ["legacy-low", "low", "high", "empty", "failed"])
    func delayedLevelsClearPersistedHighOnlyOnTheActiveModel(reply: String) async throws {
        let host = try ScratchServer.fresh()
        var restarted: ScratchServer?
        defer { (restarted ?? host).stop() }
        let gate = "release-levels"
        var env = [
            "STUB_PI_MODEL": #"{"provider":"meta","id":"first"}"#,
            "STUB_PI_MODEL_APIS": #"{"meta/second":"muse-api"}"#,
            "STUB_PI_THINKING_LEVELS_GATE_MODEL": "second",
            "STUB_PI_THINKING_LEVELS_GATE": gate,
        ]
        let levels = reply == "high" ? ["high"] : reply.hasSuffix("low") ? ["low"] : []
        let table = try JSONEncoder().encode(["first": ["high"], "second": levels])
        env["STUB_PI_THINKING_LEVELS"] = String(decoding: table, as: UTF8.self)
        if reply != "legacy-low" {
            env["STUB_PI_STATE_THINKING_LEVELS"] = "[]"
            env["STUB_PI_LEVELS_PENDING"] = "1"
        }
        if reply == "failed" { env["STUB_PI_LEVELS_FAILURE"] = "1" }
        let thread = try await PiAgent.launch(on: host, env: env, engine: .muse)
        let s = try await thread.ready()
        let pick = try await thread.request(.setThinking(expectedSessionID: s.piSessionID, generation: s.generation,
                                                        operationID: UUID(), level: "high"))
        #expect(pick.failureCode == nil)
        let change = try await thread.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation,
                                                        operationID: UUID(), model: "meta/second"))
        #expect(change.failureCode == nil)
        let before = try #require(host.server.state.agents.first { $0.id == thread.agent.id })
        #expect(before.model == "meta/second" && before.thinkingLevel == .high)
        try Data().write(to: host.dir.appendingPathComponent(gate))
        try await eventually("the delayed response") {
            FileManager.default.fileExists(atPath: host.dir.appendingPathComponent(gate + ".replied").path)
        }
        let fenced = await withCheckedContinuation { continuation in
            host.server.queue.async {
                guard let active = host.server.rpcThread(forAgent: thread.agent.id) else { return continuation.resume(returning: false) }
                active.session.request(.getState) { continuation.resume(returning: (try? $0.get().success) == true) }
            }
        }
        #expect(fenced)
        let expected: ThinkingLevel? = reply == "high" || reply == "failed" ? .high : nil
        let updated = try await thread.snapshot("late effort reconciliation") { $0.thinkingLevels == levels }
        #expect(updated.thinking == expected?.rawValue)
        let after = try #require(host.server.state.agents.first { $0.id == thread.agent.id })
        #expect(after.model == "meta/second" && after.thinkingLevel == expected)
        host.stop(keepFiles: true)
        restarted = try ScratchServer(dir: host.dir)
        let restored = try #require(restarted?.server.state.agents.first { $0.id == thread.agent.id })
        #expect(restored.model == "meta/second" && restored.thinkingLevel == expected)
    }

    @Test func modelSwitchRejectsStaleDelayedMuseLevels() async throws {
        let gate = "release-stale-muse-levels"
        let t = try Thread(bootstrap: false, env: [
            "STUB_PI_MODEL": #"{"provider":"muse","id":"first"}"#,
            "STUB_PI_MODEL_APIS": #"{"muse/second":"muse-api"}"#,
            "STUB_PI_THINKING_LEVELS": #"{"first":["off","low"],"second":["off","high"]}"#,
            "STUB_PI_THINKING_LEVELS_GATE": gate,
        ])
        defer { t.stop() }

        t.queue.async { t.state.refreshState(timeout: 20, acceptLateResponse: true) }
        try await eventually("the first Muse model state") {
            t.queue.sync { t.state.model == "muse/first" && t.state.piSessionID == "stub-session" }
        }
        let switched = await withCheckedContinuation { continuation in
            t.queue.async { t.session.request(.setModel(provider: "muse", modelId: "second")) { continuation.resume(returning: $0) } }
        }
        #expect(try switched.get().success)

        t.queue.async { t.state.refreshState(timeout: 20, acceptLateResponse: true) }
        try await eventually("the new Muse model and its own levels") {
            t.queue.sync { t.state.model == "muse/second" && t.state.thinkingLevels == ["off", "high"] }
        }
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent(gate).path, contents: nil)
        try await eventually("the stale first-model levels reply to be sent") {
            FileManager.default.fileExists(atPath: t.dir.appendingPathComponent(gate + ".replied").path)
        }
        let fence = await withCheckedContinuation { continuation in
            t.queue.async { t.session.request(.getState) { continuation.resume(returning: $0) } }
        }
        #expect(try fence.get().success)
        #expect(t.queue.sync { t.state.model == "muse/second" && t.state.thinkingLevels == ["off", "high"] })
    }

    @Test func embeddedThinkingLevelsWinOverLaterStandaloneReply() async throws {
        let gate = "release-embedded-muse-levels"
        let t = try Thread(bootstrap: false, env: [
            "STUB_PI_MODEL": #"{"provider":"muse","id":"embedded"}"#,
            "STUB_PI_THINKING_LEVELS": "off,low",
            "STUB_PI_THINKING_LEVELS_GATE": gate,
            "STUB_PI_STATE_THINKING_LEVELS": #"["off","high"]"#,
        ])
        defer { t.stop() }

        t.queue.async { t.state.refreshState(timeout: 20, acceptLateResponse: true) }
        try await eventually("embedded Muse thinking levels in get_state") {
            t.queue.sync { t.state.model == "muse/embedded" && t.state.thinkingLevels == ["off", "high"] }
        }
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent(gate).path, contents: nil)
        try await eventually("the delayed standalone levels reply to be sent") {
            FileManager.default.fileExists(atPath: t.dir.appendingPathComponent(gate + ".replied").path)
        }
        let fence = await withCheckedContinuation { continuation in
            t.queue.async { t.session.request(.getState) { continuation.resume(returning: $0) } }
        }
        #expect(try fence.get().success)
        #expect(t.queue.sync { t.state.thinkingLevels == ["off", "high"] })
    }

    /// Antigravity talks on while a command runs, and saves the command when it ends: the thread shows the saved order at once.
    @Test func whatIsSaidDuringACallSavedAtItsEndShowsAboveIt() async throws {
        for savesAtEnd in [true, false] {
            let t = try Thread()
            defer { t.stop() }
            _ = try await t.ready()
            t.queue.sync { t.state.savesCallsAtTheirEnd = savesAtEnd }
            func rows() async throws -> [String] {
                try await t.snapshot().provisional.map { $0.toolName ?? $0.blocks.compactMap(\.text).joined() }
            }
            var shown = [String]()
            try await t.feed(#"{"type":"agent_start"}"#,
                             #"{"type":"tool_execution_start","toolCallId":"a","toolName":"bash","args":{"command":"slow"}}"#,
                             #"{"type":"tool_execution_start","toolCallId":"b","toolName":"grep","args":{"pattern":"x"}}"#,
                             #"{"type":"message_start","message":{"role":"assistant","content":[],"timestamp":3}}"#,
                             #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Working on it."}}"#)
            shown = try await rows()
            #expect(shown == (savesAtEnd ? ["Working on it.", "bash", "grep"] : ["bash", "grep", "Working on it."]), "\(shown)")
            // The second command ends, and is saved, first.
            try await t.feed(#"{"type":"tool_execution_end","toolCallId":"b","toolName":"grep","result":{"content":[]},"isError":false}"#)
            shown = try await rows()
            #expect(shown == (savesAtEnd ? ["Working on it.", "grep", "bash"] : ["bash", "grep", "Working on it."]), "\(shown)")
            // A message the person sent is read while the first still runs.
            try await t.feed(#"{"type":"message_start","message":{"role":"user","content":"And this","timestamp":4}}"#)
            shown = try await rows()
            #expect(shown == (savesAtEnd ? ["Working on it.", "grep", "And this", "bash"] : ["bash", "grep", "Working on it.", "And this"]), "\(shown)")
        }
    }

    /// A real CodexBridge on synthetic app-server frames, whose host frames drive a real thread.
    final class CodexDriver: @unchecked Sendable {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID())")
        var host = [CodexFrame]()
        var server = [CodexFrame]()
        var time = Date(timeIntervalSince1970: 2_000_000_000)
        deinit { try? FileManager.default.removeItem(at: directory) }

        func open() throws -> CodexBridge {
            let environment = ["SHEPHERD_CODEX_HOME": directory.path, "SHEPHERD_CODEX_BINARY": "/fixture/codex",
                               "SHEPHERD_CODEX_SESSION": "thread", "SHEPHERD_CODEX_ACCESS": "full",
                               "SHEPHERD_CODEX_THINKING": "high"]
            let config = try CodexConfiguration(environment: environment, cwd: "/fixture", hookCommand: nil)
            let bridge = try CodexBridge(configuration: config, now: { [unowned self] in time },
                                         host: { [unowned self] in host.append($0) },
                                         server: { [unowned self] in server.append($0) })
            try bridge.initialize()
            func answer(_ method: String, _ result: CodexFrame) throws {
                let id = try #require(server.filter { $0["method"] as? String == method }.last?["id"] as? Int)
                try bridge.receiveServer(["id": id, "result": result])
            }
            try answer("initialize", ["userAgent": "fixture"])
            try answer("account/read", ["account": ["type": "apiKey"], "requiresOpenaiAuth": true])
            let efforts = ["medium", "high"].map { ["reasoningEffort": $0] }
            try answer("model/list", ["data": [
                ["model": "gpt-fixture", "isDefault": true, "defaultReasoningEffort": "medium",
                 "supportedReasoningEfforts": efforts, "serviceTiers": [["id": "priority"]]] as CodexFrame]])
            try answer("thread/start", ["thread": ["id": "native"], "model": "gpt-fixture",
                                                "approvalPolicy": ["granular": ["sandbox_approval": true, "rules": false,
                                                                                "mcp_elicitations": true]],
                                                "approvalsReviewer": "user",
                                                "sandbox": ["type": "dangerFullAccess", "networkAccess": false] as CodexFrame])
            host.removeAll()
            return bridge
        }

        func params(_ method: String) throws -> CodexFrame {
            try #require(server.filter { $0["method"] as? String == method }.last?["params"] as? CodexFrame)
        }
    }

    /// Codex runs overlapping commands while it talks on: the live thread and the reopened history read the same —
    /// the commentary above both commands, in completion order, with their outputs.
    @Test func codexOverlappingCallsReadTheSameLiveAndReopened() async throws {
        let driver = CodexDriver()
        let bridge = try driver.open()
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        t.queue.sync { t.state.savesCallsAtTheirEnd = AgentEngine.codex.savesCallsAtTheirEnd }
        #expect(AgentEngine.codex.savesCallsAtTheirEnd && AgentEngine.antigravity.savesCallsAtTheirEnd
            && AgentEngine.muse.savesCallsAtTheirEnd && AgentEngine.claude.savesCallsAtTheirEnd
            && AgentEngine.kestrel.savesCallsAtTheirEnd)
        #expect(!AgentEngine.pi.savesCallsAtTheirEnd)

        var fed = 0
        func pendingFrames() -> [CodexFrame] {
            let frames = Array(driver.host[fed...])
            fed = driver.host.count
            return frames.filter { $0["type"] as? String != "response" }
        }
        func feed(_ frames: [CodexFrame]) async throws {
            for frame in frames {
                try await t.feed(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
            }
        }
        func item(_ method: String, _ item: CodexFrame) throws {
            try bridge.receiveServer(["method": method, "params": ["threadId": "native", "turnId": "t",
                                                                 "item": item] as CodexFrame])
        }

        try bridge.receiveHost(["type": "prompt", "id": "p", "message": "go"])
        try await feed(pendingFrames())
        let startID = try #require(driver.server.filter { $0["method"] as? String == "turn/start" }.last?["id"] as? Int)
        try bridge.receiveServer(["id": startID, "result": ["turn": ["id": "t"]]])
        try await feed(pendingFrames())
        // Codex records the prompt, starts a slow command, talks on, and starts a second one.
        let client = try #require(try driver.params("turn/start")["clientUserMessageId"] as? String)
        driver.time.addTimeInterval(1)
        try item("item/completed", ["type": "userMessage", "id": "u-\(client)", "clientId": client, "content": [CodexFrame]()])
        try await feed(pendingFrames())
        driver.time.addTimeInterval(1)
        try item("item/started", ["type": "commandExecution", "id": "a", "command": "/bin/zsh -lc 'python3 extract.py'",
                                              "status": "inProgress"])
        try await feed(pendingFrames())
        driver.time.addTimeInterval(1)
        try bridge.receiveServer(["method": "item/agentMessage/delta",
                                  "params": ["threadId": "native", "turnId": "t", "itemId": "m",
                                             "delta": "Working on it."] as CodexFrame])
        try await feed(pendingFrames())
        driver.time.addTimeInterval(1)
        try item("item/started", ["type": "commandExecution", "id": "b", "command": "/bin/zsh -lc 'ls -la'",
                                              "status": "inProgress"])
        try await feed(pendingFrames())
        // The second command ends first: saved above the still-running first one, live and settled alike.
        driver.time.addTimeInterval(1)
        try item("item/completed", ["type": "commandExecution", "id": "b", "command": "ls -la", "status": "completed",
                                                "exitCode": 0, "aggregatedOutput": "total 8\nb-marker"])
        let bFrames = pendingFrames()
        #expect(bFrames.map { $0["type"] as? String } == ["tool_execution_end", "message_end"])
        try await feed(Array(bFrames.prefix(1)))
        var snapshot = try await t.snapshot()
        let liveTools = snapshot.provisional.filter { $0.toolName != nil }
        #expect(liveTools.map(\.toolCallID) == ["b", "a"])
        #expect(liveTools.map(\.status) == ["complete", "running"])
        let shown = snapshot.messages + snapshot.provisional
        let commentary = try #require(shown.firstIndex { $0.blocks.contains { $0.text == "Working on it." } })
        let ended = try #require(shown.firstIndex { $0.toolCallID == "b" })
        #expect(commentary < ended, "what was said meanwhile stays above the command")
        try await feed(Array(bFrames.suffix(1)))
        // Then the first one ends: live reads the commentary, then both commands in completion order.
        driver.time.addTimeInterval(1)
        try item("item/completed", ["type": "commandExecution", "id": "a", "command": "python3 extract.py",
                                                "status": "completed", "exitCode": 0, "aggregatedOutput": "extracted\na-marker"])
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        let live = snapshot.provisional
        #expect(live.map(\.role) == ["user", "assistant", "assistant", "assistant", "toolResult", "toolResult"])
        let tools = live.filter { $0.toolName != nil }
        #expect(tools.map(\.toolCallID) == ["b", "a"])
        #expect(tools.map(\.status) == ["complete", "complete"])
        #expect(tools.map(\.entryID) == ["provisional:tool:b", "provisional:tool:a"])
        #expect(tools.map(\.isError) == [false, false])
        #expect(tools.map { $0.blocks.compactMap(\.text).joined() } == ["total 8\nb-marker", "extracted\na-marker"])
        #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("extract.py"))
        #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("ls -la"))
        // Reopened: the transcript replayed as history reads the same, grouped alike.
        let saved = try bridge.conversation.transcript.lines.map { try JSONDecoder().decode(RPCMessage.self, from: $0) }
        let reopened = RPCThreadState.projectHistory(saved)
        #expect(reopened.map(\.role) == live.map(\.role))
        let reopenedTools = reopened.filter { $0.role == "toolResult" }
        #expect(reopenedTools.map(\.toolCallID) == tools.map(\.toolCallID))
        #expect(reopenedTools.map(\.entryID) == ["t:b", "t:a"])
        #expect(reopenedTools.map { $0.blocks.compactMap(\.text).joined() }
            == tools.map { $0.blocks.compactMap(\.text).joined() })
        func activityCalls(_ rows: [NativeThreadMessage]) -> [String] {
            nativeTurnPresentation(rows, live: false).items.flatMap { item -> [String] in
                if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map { "\($0.id)\n\($0.output)" } } else { [] }
            }
        }
        #expect(activityCalls(live) == activityCalls(reopened))
        #expect(activityCalls(reopened) == ["b\ntotal 8\nb-marker", "a\nextracted\na-marker"])
        let regrouped = nativeTurnPresentation(reopened, live: false)
        let prose = regrouped.items.compactMap { if case .prose(_, let text, _) = $0 { text } else { nil } }
        #expect(prose == ["Working on it."])
        // The turn settles with nothing running and nothing left live.
        try bridge.receiveServer(["method": "turn/completed", "params": ["threadId": "native",
                                                                        "turn": ["id": "t", "status": "completed"]] as CodexFrame])
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        #expect(!snapshot.running)
        #expect(snapshot.provisional.isEmpty)
    }

    /// A real MuseBridge on synthetic MSP frames, whose host frames drive a real thread.
    final class MuseDriver: @unchecked Sendable {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muse-\(UUID())")
        var host = [MuseFrame]()
        var server = [MuseFrame]()
        deinit { try? FileManager.default.removeItem(at: directory) }

        func open() throws -> MuseBridge {
            let environment = ["SHEPHERD_MUSE_HOME": directory.path, "SHEPHERD_MUSE_BINARY": "/fixture/muse",
                               "SHEPHERD_MUSE_SESSION": "thread", "SHEPHERD_MUSE_MODEL": "spark",
                               "SHEPHERD_MUSE_THINKING": "high"]
            let config = try MuseConfiguration(environment: environment, cwd: "/fixture")
            let bridge = try MuseBridge(configuration: config,
                                        host: { [unowned self] in host.append($0) },
                                        server: { [unowned self] in server.append($0) })
            try bridge.initialize()
            try bridge.receiveHost(["id": "state", "type": "get_state"])
            try bridge.receiveServer(["id": 1, "result": ["schema": ["version": 1], "sessionDurability": "durable",
                                                          "grantedCapabilities": ["sessionMcp"]] as MuseFrame])
            try bridge.receiveServer(["id": 2, "result": ["session": ["sessionId": "native", "modelId": config.model]]])
            host.removeAll()
            return bridge
        }

        func params(_ method: String) throws -> MuseFrame {
            try #require(server.filter { $0["method"] as? String == method }.last?["params"] as? MuseFrame)
        }

        func answerTurnStart(_ bridge: MuseBridge, turn: String, disposition: String? = nil) throws {
            let id = try #require(server.filter { $0["method"] as? String == "turn/start" }.last?["id"] as? Int)
            var result: MuseFrame = ["turnId": turn]
            if let disposition { result["disposition"] = disposition }
            try bridge.receiveServer(["id": id, "result": result])
        }
    }

    /// Muse runs overlapping commands while it talks on, takes a queued followup, and runs it next: the live
    /// thread and the reopened history read the same throughout.
    @Test func museOverlappingCallsReadTheSameLiveAndReopened() async throws {
        let driver = MuseDriver()
        let bridge = try driver.open()
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        t.queue.sync { t.state.savesCallsAtTheirEnd = AgentEngine.muse.savesCallsAtTheirEnd }

        var fed = 0
        func pendingFrames() -> [MuseFrame] {
            let frames = Array(driver.host[fed...])
            fed = driver.host.count
            return frames.filter { $0["type"] as? String != "response" }
        }
        func feed(_ frames: [MuseFrame]) async throws {
            for frame in frames {
                try await t.feed(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
            }
        }
        func item(_ method: String, turn: String = "t1", _ item: MuseFrame) throws {
            try bridge.receiveServer(["method": method, "params": ["turnId": turn, "item": item] as MuseFrame])
        }
        func shell(_ id: String, _ command: String, output: String? = nil) -> MuseFrame {
            var item: MuseFrame = ["kind": "toolCall", "itemId": id, "tool": "shell", "callId": id,
                                   "args": #"{"command":"\#(command)"}"#]
            if let output { item["visibleOutput"] = output; item["status"] = "completed" }
            return item
        }

        try bridge.receiveHost(["type": "prompt", "id": "p1", "message": "go"])
        try await feed(pendingFrames())
        try driver.answerTurnStart(bridge, turn: "t1")
        try await feed(pendingFrames())
        let first = try #require(try driver.params("turn/start")["commandId"] as? String)
        try bridge.receiveServer(["method": "turn/started", "params": ["turnId": "t1"]])
        try await feed(pendingFrames())
        // Muse records the prompt, starts a slow command, talks on, and starts a second one.
        try item("item/completed", ["kind": "userMessage", "itemId": "u1", "commandId": first, "text": "go"])
        try await feed(pendingFrames())
        try item("item/started", shell("a", "python3 extract.py"))
        try await feed(pendingFrames())
        try item("item/completed", ["kind": "agentMessage", "itemId": "m", "text": "Working on it."])
        try await feed(pendingFrames())
        try item("item/started", shell("b", "ls -la"))
        try await feed(pendingFrames())
        // Progress on the second command shows live, while it runs.
        try bridge.receiveServer(["method": "item/delta", "params": ["turnId": "t1", "itemId": "b",
                                                                    "field": "output", "delta": "partial-listing"] as MuseFrame])
        try await feed(pendingFrames())
        var snapshot = try await t.snapshot()
        #expect(snapshot.provisional.first { $0.toolCallID == "b" }?.blocks.compactMap(\.text).joined()
            .contains("partial-listing") == true)
        // A followup sent meanwhile is queued server-side, silently.
        try bridge.receiveHost(["type": "prompt", "id": "p2", "message": "and tests"])
        try driver.answerTurnStart(bridge, turn: "t1", disposition: "queued")
        #expect(pendingFrames().isEmpty)
        let second = try #require(try driver.params("turn/start")["commandId"] as? String)
        // The second command ends first: saved above the still-running first one, live and settled alike.
        try item("item/completed", shell("b", "ls -la", output: "total 8\nb-marker"))
        let bFrames = pendingFrames()
        #expect(bFrames.map { $0["type"] as? String } == ["tool_execution_end", "message_end"])
        try await feed(Array(bFrames.prefix(1)))
        snapshot = try await t.snapshot()
        let liveTools = snapshot.provisional.filter { $0.toolName != nil }
        #expect(liveTools.map(\.toolCallID) == ["b", "a"])
        #expect(liveTools.map(\.status) == ["complete", "running"])
        let shown = snapshot.messages + snapshot.provisional
        let commentary = try #require(shown.firstIndex { $0.blocks.contains { $0.text == "Working on it." } })
        let ended = try #require(shown.firstIndex { $0.toolCallID == "b" })
        #expect(commentary < ended, "what was said meanwhile stays above the command")
        try await feed(Array(bFrames.suffix(1)))
        // Then the first one ends: live reads the commentary, then both commands in completion order.
        try item("item/completed", shell("a", "python3 extract.py", output: "extracted\na-marker"))
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        let live = snapshot.provisional
        #expect(live.map(\.role) == ["user", "assistant", "assistant", "assistant", "toolResult", "toolResult"])
        let tools = live.filter { $0.toolName != nil }
        #expect(tools.map(\.toolCallID) == ["b", "a"])
        #expect(tools.map(\.status) == ["complete", "complete"])
        #expect(tools.map(\.entryID) == ["provisional:tool:b", "provisional:tool:a"])
        #expect(tools.map { $0.blocks.compactMap(\.text).joined() }.map { $0.contains("b-marker") } == [true, false])
        #expect(tools.map { $0.blocks.compactMap(\.text).joined() }.map { $0.contains("a-marker") } == [false, true])
        #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("extract.py"))
        #expect(tools.compactMap(\.argumentsText).joined(separator: "\n").contains("ls -la"))
        // Reopened: the transcript replayed as history reads the same, grouped alike.
        func reopened() throws -> [NativeThreadMessage] {
            let saved = try #require(try bridge.history.page([:])["messages"] as? [MuseFrame])
            let messages = try JSONDecoder().decode([RPCMessage].self, from: JSONSerialization.data(withJSONObject: saved))
            return RPCThreadState.projectHistory(messages)
        }
        func activityCalls(_ rows: [NativeThreadMessage]) -> [String] {
            nativeTurnPresentation(rows, live: false).items.flatMap { item -> [String] in
                if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map { "\($0.id)\n\($0.output)" } } else { [] }
            }
        }
        var replayed = try reopened()
        #expect(replayed.map(\.role) == live.map(\.role))
        let reopenedTools = replayed.filter { $0.role == "toolResult" }
        #expect(reopenedTools.map(\.toolCallID) == tools.map(\.toolCallID))
        #expect(reopenedTools.map(\.entryID) == ["t:b", "t:a"])
        #expect(reopenedTools.map { $0.blocks.compactMap(\.text).joined() }
            == tools.map { $0.blocks.compactMap(\.text).joined() })
        #expect(activityCalls(live) == activityCalls(replayed))
        // The followup runs next, still live: everything stays provisional until the run ends.
        try bridge.receiveServer(["method": "turn/started", "params": ["turnId": "t2"]])
        try bridge.receiveServer(["method": "turn/unqueued", "params": ["turnId": "t1"]])
        try await feed(pendingFrames())
        try item("item/completed", turn: "t2", ["kind": "userMessage", "itemId": "u2", "commandId": second, "text": "and tests"])
        try item("item/completed", turn: "t2", ["kind": "agentMessage", "itemId": "m2", "text": "On it."])
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        let both = snapshot.provisional
        #expect(both.map(\.role) == ["user", "assistant", "assistant", "assistant", "toolResult", "toolResult",
                                     "user", "assistant"])
        #expect(both.compactMap { $0.role == "user" ? $0.blocks.compactMap(\.text).joined() : nil } == ["go", "and tests"])
        replayed = try reopened()
        #expect(replayed.map(\.role) == both.map(\.role))
        #expect(activityCalls(both) == activityCalls(replayed))
        let regrouped = nativeTurnPresentation(replayed, live: false)
        let prose = regrouped.items.compactMap { if case .prose(_, let text, _) = $0 { text } else { nil } }
        #expect(prose == ["Working on it.", "On it."])
        // The run settles with nothing running and nothing left live.
        try bridge.receiveServer(["method": "turn/completed", "params": ["turnId": "t2", "terminal": "completed"]])
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        #expect(!snapshot.running)
        #expect(snapshot.provisional.isEmpty)
    }

    /// A real ClaudeAdapter on synthetic stream-json, whose relayed frames drive a real thread.
    final class ClaudeDriver: @unchecked Sendable {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID())")
        var frames = [[String: Any]]()
        private var buffer = Data()
        deinit { try? FileManager.default.removeItem(at: directory) }

        func open() throws -> (ClaudeAdapter, URL) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let session = directory.appendingPathComponent("session-\(UUID()).json")
            let relay = ClaudeToolRelay(sink: { [unowned self] in append($0) })
            return (try ClaudeAdapter(["--session", session.path, "--model", "sonnet"], relay: relay), session)
        }

        func append(_ data: Data) {
            buffer += data
            while let end = buffer.firstIndex(of: 10) {
                if let frame = try? JSONSerialization.jsonObject(with: buffer[..<end]) as? [String: Any] { frames.append(frame) }
                buffer.removeSubrange(...end)
            }
        }
    }

    /// Claude Code's overlapping calls read the same live and reopened, whichever order its results arrive in.
    /// (Prompt delivery needs its CLI, so a queued followup has no synthetic path; Muse's test covers one running.)
    @Test func claudeOverlappingCallsReadTheSameLiveAndReopened() async throws {
        for order in [["b", "a"], ["a", "b"]] {
            try await claudeRun(results: order)
        }
    }

    private func claudeRun(results order: [String]) async throws {
        let driver = ClaudeDriver()
        let (adapter, session) = try driver.open()
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        t.queue.sync { t.state.savesCallsAtTheirEnd = AgentEngine.claude.savesCallsAtTheirEnd }

        var fed = 0
        func pendingFrames() -> [[String: Any]] {
            let frames = Array(driver.frames[fed...])
            fed = driver.frames.count
            return frames.filter { $0["type"] as? String != "response" }
        }
        func feed(_ frames: [[String: Any]]) async throws {
            for frame in frames {
                try await t.feed(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
            }
        }
        func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }
        func use(_ id: String, _ command: String) -> [String: Any] {
            ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]
        }
        let outputs = ["a": "extracted\na-marker", "b": "total 8\nb-marker"]
        // Claude answers, starts a slow command, talks on while it runs, and starts a second one.
        try adapter.consume(["type": "assistant", "message": ["content": [
            text("Starting extract."), use("a", "python3 extract.py")]]])
        try await feed(pendingFrames())
        try adapter.consume(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "Working on it."]]])
        try await feed(pendingFrames())
        var snapshot = try await t.snapshot()
        #expect(snapshot.provisional.contains { $0.blocks.contains { $0.text == "Working on it." } }, "progress shows live")
        try adapter.consume(["type": "assistant", "message": ["content": [
            text("Working on it."), use("b", "ls -la")]]])
        try await feed(pendingFrames())
        // Its results arrive in the order Claude Code supplies them.
        try adapter.consume(["type": "user", "message": ["content": order.map { id in
            ["type": "tool_result", "tool_use_id": id,
             "content": [["type": "text", "text": outputs[id] ?? ""]]] }]])
        let resultFrames = pendingFrames()
        let firstEnd = try #require(resultFrames.firstIndex { $0["type"] as? String == "tool_execution_end" })
        try await feed(Array(resultFrames[...firstEnd]))
        snapshot = try await t.snapshot()
        let liveTools = snapshot.provisional.filter { $0.toolName != nil }
        #expect(liveTools.map(\.toolCallID) == order, "\(order)")
        #expect(liveTools.map(\.status) == ["complete", "running"], "\(order)")
        try await feed(Array(resultFrames[(firstEnd + 1)...]))
        try adapter.consume(["type": "result", "is_error": false])
        try await feed(pendingFrames())
        snapshot = try await t.snapshot()
        let live = snapshot.provisional
        // No CLI runs in this test, so no agent lifecycle frames end the turn: everything stays live.
        #expect(live.map(\.role) == ["assistant", "assistant", "toolResult", "toolResult"], "\(order)")
        let tools = live.filter { $0.toolName != nil }
        #expect(tools.map(\.toolCallID) == order, "\(order)")
        #expect(tools.map(\.status) == ["complete", "complete"], "\(order)")
        #expect(tools.map(\.entryID) == order.map { "provisional:tool:\($0)" }, "\(order)")
        #expect(tools.map { $0.blocks.compactMap(\.text).joined() } == order.map { outputs[$0] ?? "" }, "\(order)")
        // Reopened: the session file replayed as history reads the same, grouped alike.
        let saved = try Data(contentsOf: session).split(separator: 10).map { try JSONDecoder().decode(RPCMessage.self, from: $0) }
        let reopened = RPCThreadState.projectHistory(saved)
        #expect(reopened.map(\.role) == live.map(\.role), "\(order)")
        let reopenedTools = reopened.filter { $0.role == "toolResult" }
        #expect(reopenedTools.map(\.toolCallID) == tools.map(\.toolCallID), "\(order)")
        #expect(reopenedTools.map(\.entryID) == order.map { "t:\($0)" }, "\(order)")
        #expect(reopenedTools.map { $0.blocks.compactMap(\.text).joined() }
            == tools.map { $0.blocks.compactMap(\.text).joined() }, "\(order)")
        func activityCalls(_ rows: [NativeThreadMessage]) -> [String] {
            nativeTurnPresentation(rows, live: false).items.flatMap { item -> [String] in
                if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map { "\($0.id)\n\($0.output)" } } else { [] }
            }
        }
        #expect(activityCalls(live) == activityCalls(reopened), "\(order)")
        let regrouped = nativeTurnPresentation(reopened, live: false)
        let prose = regrouped.items.compactMap { if case .prose(_, let text, _) = $0 { text } else { nil } }
        #expect(prose == ["Starting extract.", "Working on it."], "\(order)")
    }

    /// Kestrel (`Package.swift` pin, currently 0.1.22) appends each message to its transcript as it ends
    /// (`KestrelRPC.Transcript.append`, called per event in `Server.run`, never from AgentCore's call-ordered
    /// `newMessages`): results land in completion order, and a host message lands where it arrives. The thread shows
    /// running calls last, converging with that replay. If the pin moves, recheck `Transcript.append`'s call sites in
    /// the new KestrelRPC `Server.run` (0.1.22 verified identical to 0.1.21: thinking-level metadata only).
    @Test func kestrelOverlappingCallsReadTheSameLiveAndReopened() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        t.queue.sync { t.state.savesCallsAtTheirEnd = AgentEngine.kestrel.savesCallsAtTheirEnd }
        let reply = #"{"role":"assistant","content":[{"type":"text","text":"Working."},{"type":"toolCall","id":"a","name":"bash","arguments":{"command":"python3 extract.py"}},{"type":"toolCall","id":"b","name":"bash","arguments":{"command":"ls -la"}}],"stopReason":"toolUse","timestamp":2}"#
        func result(_ id: String, _ output: String, at time: Int) -> String {
            #"{"role":"toolResult","toolCallId":"\#(id)","toolName":"bash","content":[{"type":"text","text":"\#(output)"}],"isError":false,"timestamp":\#(time)}"#
        }
        let resultB = result("b", "total 8\\nb-marker", at: 3)
        let resultA = result("a", "extracted\\na-marker", at: 5)
        let hostMessage = #"{"role":"custom","customType":"shepherd.hook","content":"Hook ran.","display":true,"timestamp":4}"#
        try await t.feed(#"{"type":"agent_start"}"#, #"{"type":"turn_start"}"#,
                         #"{"type":"message_start","message":{"role":"assistant","content":[],"timestamp":1,"stopReason":"stop"}}"#,
                         #"{"type":"message_end","message":\#(reply)}"#,
                         #"{"type":"tool_execution_start","toolCallId":"a","toolName":"bash","args":{"command":"python3 extract.py"}}"#,
                         #"{"type":"tool_execution_start","toolCallId":"b","toolName":"bash","args":{"command":"ls -la"}}"#,
                         #"{"type":"tool_execution_end","toolCallId":"b","toolName":"bash","result":{"content":[{"type":"text","text":"total 8\nb-marker"}]},"isError":false}"#,
                         #"{"type":"message_start","message":\#(resultB)}"#, #"{"type":"message_end","message":\#(resultB)}"#)
        var snapshot = try await t.snapshot()
        var liveTools = snapshot.provisional.filter { $0.toolName != nil }
        #expect(liveTools.map(\.toolCallID) == ["b", "a"])
        #expect(liveTools.map(\.status) == ["complete", "running"])
        let shown = snapshot.messages + snapshot.provisional
        let commentary = try #require(shown.firstIndex { $0.blocks.contains { $0.text == "Working." } })
        let ended = try #require(shown.firstIndex { $0.toolCallID == "b" })
        #expect(commentary < ended)
        try await t.feed(#"{"type":"turn_end","message":\#(reply),"toolResults":[\#(resultB)]}"#,
                         #"{"type":"message_start","message":\#(hostMessage)}"#, #"{"type":"message_end","message":\#(hostMessage)}"#,
                         #"{"type":"tool_execution_end","toolCallId":"a","toolName":"bash","result":{"content":[{"type":"text","text":"extracted\na-marker"}]},"isError":false}"#,
                         #"{"type":"message_start","message":\#(resultA)}"#, #"{"type":"message_end","message":\#(resultA)}"#)
        snapshot = try await t.snapshot()
        let live = snapshot.provisional
        // A displayed custom message joins the thread through history, never live; the replay below holds it.
        #expect(live.map(\.role) == ["assistant", "toolResult", "toolResult"])
        liveTools = live.filter { $0.toolName != nil }
        #expect(liveTools.map(\.toolCallID) == ["b", "a"])
        #expect(liveTools.map(\.status) == ["complete", "complete"])
        #expect(liveTools.map(\.entryID) == ["provisional:tool:b", "provisional:tool:a"])
        #expect(liveTools.map { $0.blocks.compactMap(\.text).joined() } == ["total 8\nb-marker", "extracted\na-marker"])
        // Reopened: the transcript replayed as history reads B, the message, then A, with output attached.
        let saved = try JSONDecoder().decode([RPCMessage].self, from: Data("[\(reply),\(resultB),\(hostMessage),\(resultA)]".utf8))
        let reopened = RPCThreadState.projectHistory(saved)
        #expect(reopened.map(\.role) == ["assistant", "toolResult", "custom", "toolResult"])
        let reopenedTools = reopened.filter { $0.role == "toolResult" }
        #expect(reopenedTools.map(\.toolCallID) == liveTools.map(\.toolCallID))
        #expect(reopenedTools.map(\.entryID) == ["t:b", "t:a"])
        #expect(reopened.first { $0.role == "custom" }?.blocks.compactMap(\.text).joined() == "Hook ran.")
        #expect(reopenedTools.map { $0.blocks.compactMap(\.text).joined() }
            == liveTools.map { $0.blocks.compactMap(\.text).joined() })
        func activityCalls(_ rows: [NativeThreadMessage]) -> [String] {
            nativeTurnPresentation(rows, live: false).items.flatMap { item -> [String] in
                if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map { "\($0.id)\n\($0.output)" } } else { [] }
            }
        }
        #expect(activityCalls(live) == ["b\ntotal 8\nb-marker", "a\nextracted\na-marker"])
        #expect(activityCalls(reopened) == activityCalls(live))
        try await t.feed(#"{"type":"agent_end","messages":[\#(reply)]}"#, #"{"type":"agent_settled"}"#)
        snapshot = try await t.snapshot()
        #expect(!snapshot.running)
        #expect(snapshot.provisional.isEmpty)
    }

    /// Pinned pi 1.10.0 emits execution ends in completion order but saves results in start order (after Promise.all),
    /// queuing commentary until turn_end: start order is its live and reopened order alike, so it keeps start order.
    /// Negative control: the same shape under running-last diverges mid-run and stays diverged.
    @Test func piStartOrderIsItsLiveAndReopenedOrder() async throws {
        for savesAtEnd in [false, true] {
            try await piLeg(savesAtEnd: savesAtEnd)
        }
    }

    private func piLeg(savesAtEnd: Bool) async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        // False is the policy value (`AgentEngine.pi.savesCallsAtTheirEnd`); true is the counterfactual.
        t.queue.sync { t.state.savesCallsAtTheirEnd = savesAtEnd }
        let reply = #"{"role":"assistant","content":[{"type":"text","text":"Working."},{"type":"toolCall","id":"a","name":"bash","arguments":{"command":"python3 extract.py"}},{"type":"toolCall","id":"b","name":"bash","arguments":{"command":"ls -la"}}],"stopReason":"toolUse","timestamp":2}"#
        func result(_ id: String, _ output: String, at time: Int) -> String {
            #"{"role":"toolResult","toolCallId":"\#(id)","toolName":"bash","content":[{"type":"text","text":"\#(output)"}],"isError":false,"timestamp":\#(time)}"#
        }
        let resultA = result("a", "extracted\\na-marker", at: 5)
        let resultB = result("b", "total 8\\nb-marker", at: 6)
        try await t.feed(#"{"type":"agent_start"}"#, #"{"type":"turn_start"}"#,
                         #"{"type":"message_start","message":{"role":"assistant","content":[],"timestamp":1,"stopReason":"stop"}}"#,
                         #"{"type":"message_end","message":\#(reply)}"#,
                         #"{"type":"tool_execution_start","toolCallId":"a","toolName":"bash","args":{"command":"python3 extract.py"}}"#,
                         #"{"type":"tool_execution_start","toolCallId":"b","toolName":"bash","args":{"command":"ls -la"}}"#,
                         #"{"type":"tool_execution_end","toolCallId":"b","toolName":"bash","result":{"content":[{"type":"text","text":"total 8\nb-marker"}]},"isError":false}"#)
        var snapshot = try await t.snapshot()
        let mid = snapshot.provisional.filter { $0.toolName != nil }
        #expect(mid.map(\.toolCallID) == (savesAtEnd ? ["b", "a"] : ["a", "b"]), "savesAtEnd: \(savesAtEnd)")
        #expect(mid.map(\.status) == (savesAtEnd ? ["complete", "running"] : ["running", "complete"]), "savesAtEnd: \(savesAtEnd)")
        try await t.feed(#"{"type":"tool_execution_end","toolCallId":"a","toolName":"bash","result":{"content":[{"type":"text","text":"extracted\na-marker"}]},"isError":false}"#,
                         #"{"type":"message_end","message":\#(resultA)}"#,
                         #"{"type":"message_end","message":\#(resultB)}"#,
                         #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"First."}],"stopReason":"stop","timestamp":7}}"#,
                         #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Second."}],"stopReason":"stop","timestamp":8}}"#)
        snapshot = try await t.snapshot()
        let live = snapshot.provisional
        #expect(live.map(\.role) == ["assistant", "toolResult", "toolResult", "assistant", "assistant"], "savesAtEnd: \(savesAtEnd)")
        let tools = live.filter { $0.toolName != nil }
        let saved = try JSONDecoder().decode([RPCMessage].self, from: Data("[\(reply),\(resultA),\(resultB)]".utf8))
        let reopenedTools = RPCThreadState.projectHistory(saved).filter { $0.role == "toolResult" }
        if savesAtEnd {
            #expect(tools.map(\.toolCallID) == ["b", "a"], "running-last diverges from pi's start-order replay")
            #expect(reopenedTools.map(\.toolCallID) == ["a", "b"])
        } else {
            #expect(tools.map(\.toolCallID) == ["a", "b"])
            #expect(tools.map(\.status) == ["complete", "complete"])
            #expect(reopenedTools.map(\.toolCallID) == tools.map(\.toolCallID))
            let regrouped = nativeTurnPresentation(RPCThreadState.projectHistory(
                try JSONDecoder().decode([RPCMessage].self, from: Data("[\(reply),\(resultA),\(resultB)]".utf8))), live: false)
            #expect(regrouped.items.compactMap { item -> [String]? in
                if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map(\.id) } else { nil } } == [["a", "b"]])
        }
        try await t.feed(#"{"type":"turn_end"}"#, #"{"type":"agent_end"}"#, #"{"type":"agent_settled"}"#)
        snapshot = try await t.snapshot()
        #expect(!snapshot.running)
        #expect(snapshot.provisional.isEmpty)
    }

    /// Whatever the harness left out, a settled thread has nothing running: a call with no end reads stopped.
    @Test func aSettledThreadHasNothingRunning() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#,
                         #"{"type":"tool_execution_start","toolCallId":"render","toolName":"bash","args":{"command":"sh render.sh"}}"#,
                         #"{"type":"message_start","message":{"role":"assistant","content":[{"type":"text","text":"half"}],"timestamp":5000}}"#,
                         #"{"type":"agent_end"}"#, #"{"type":"agent_settled"}"#)
        try await t.historySettled()
        let snapshot = try await t.snapshot()
        #expect(!snapshot.running)
        #expect(snapshot.provisional.first { $0.toolCallID == "render" }?.status == "aborted")
        #expect(!snapshot.provisional.contains { $0.status == "running" || $0.status == "streaming" })
    }

    /// A reply over with work still in the background is not a finished thread: it runs, and says what it waits for.
    @Test func aThreadWaitingOnBackgroundWorkSaysSoAndRuns() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#)
        let waiting = try await t.feedThenSnapshot(#"{"type":"background_wait","on":"Render the page"}"#)
        #expect(waiting.running && waiting.backgroundWork == "Render the page")
        let since = try #require(waiting.backgroundSince)
        // The work changes while the wait goes on: its clock doesn't start again.
        let less = try await t.feedThenSnapshot(#"{"type":"background_wait","on":"Render"}"#)
        #expect(less.backgroundWork == "Render" && less.backgroundSince == since)
        let after = try await t.feedThenSnapshot(#"{"type":"background_wait"}"#)
        #expect(after.running && after.backgroundWork == nil && after.backgroundSince == nil)
    }

    /// The thread lists its background tasks while the turn runs, serves the end of what one printed from the file its harness
    /// named, and nothing for a task it doesn't list or a file that isn't a plain one.
    @Test func aThreadListsBackgroundTasksAndServesTheirOutput() async throws {
        let t = try Thread()
        defer { t.stop() }
        let ready = try await t.ready()
        #expect(ready.backgroundTasks == nil && !ready.supportedActions.contains("backgroundTasks"))
        let folder = try makeScratchDirectory("background-output")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("b1.output"), link = folder.appendingPathComponent("b2.output")
        try Data("old\n\u{1B}[32m10%\r90%\u{1B}[0m\nLinking\n".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try await t.feed(#"{"type":"agent_start"}"#)
        let listed = try await t.feedThenSnapshot(#"{"type":"background_tasks","tasks":[{"id":"b1","title":"Build","startedAt":5,"outputFile":"\#(file.path)"},{"id":"b2","title":"Test","startedAt":6,"outputFile":"\#(link.path)"}]}"#)
        #expect(listed.backgroundTasks?.map(\.title) == ["Build", "Test"] && listed.supportedActions.contains("backgroundTasks"))
        func output(_ id: String) async -> NativeThreadResult { await t.request(.backgroundOutput(expectedSessionID: listed.piSessionID, taskID: id)) }
        #expect(await output("b1") == .backgroundOutput(value: NativeBackgroundOutput(taskID: "b1", text: "old\n90%\nLinking")))
        for id in ["b2", "b3"] {
            guard case .failure(let code, _) = await output(id) else { Issue.record("\(id) was read"); continue }
            #expect(code == "output_unavailable")
        }
        let after = try await t.feedThenSnapshot(#"{"type":"agent_settled"}"#)
        #expect(after.backgroundTasks == nil && !after.supportedActions.contains("backgroundTasks"))
    }

    /// Claude Code's adapter records a call it never heard back from before the turn ends.
    @Test func aCallRecordedAsStoppedEndsAtOnce() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#,
                         #"{"type":"tool_execution_start","toolCallId":"render","toolName":"bash","args":{}}"#)
        let snapshot = try await t.feedThenSnapshot(#"{"type":"message_end","message":{"role":"toolResult","toolCallId":"render","toolName":"bash","content":[],"isError":true,"stopReason":"aborted","timestamp":6000}}"#)
        #expect(snapshot.messages.filter { $0.toolCallID == "render" }.map(\.status) == [])
        #expect(snapshot.provisional.filter { $0.toolCallID == "render" }.map(\.status) == ["aborted"])
    }

    /// An older build handed over a settled thread with a row still running; reading it heals it.
    @Test func aHandedOverSettledThreadHasNothingRunning() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#,
                         #"{"type":"tool_execution_start","toolCallId":"render","toolName":"bash","args":{}}"#)
        t.queue.sync {
            var saved = t.state.handoff
            saved.running = false
            t.state.adopt(saved)
        }
        #expect(try await t.snapshot().provisional.filter { $0.toolCallID == "render" }.map(\.status) == ["aborted"])
    }

    /// A snapshot catches retry A while the status is Done; A fails and clears without starting pi; a snapshot a minute later catches
    /// retry B. The host was idle between them, so B is a new disagreement and must not warn at once.
    @Test func aSecondRetryCaughtAfterAGapDoesNotWarnTheRunDisagreement() throws {
        let h = try Thread(bootstrap: false)
        defer { h.stop() }
        let start = ContinuousClock.now
        let warned = h.queue.sync {
            h.state.retryDispatch = UUID()
            let first = h.state.runDisagreement.shouldWarn(disagrees: true, now: start)
            h.state.retryDispatch = nil
            h.state.retryDispatch = UUID()
            let second = h.state.runDisagreement.shouldWarn(disagrees: true, now: start + .seconds(60))
            return [first, second]
        }
        #expect(warned == [false, false])
    }

    @Test func combinedOriginsLoadKeepsLegacyAndUnreadableFileFallbacks() throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let file = dir.appendingPathComponent("session.json")
        let missing = store.loadSession(sessionID: "session")
        #expect(missing.entries.isEmpty && missing.questions.isEmpty)

        try Data("{broken".utf8).write(to: file)
        let corrupt = store.loadSession(sessionID: "session")
        #expect(corrupt.entries.isEmpty && corrupt.questions.isEmpty)

        try Data(#"{"version":1,"entries":[{"id":"user:1","record":{"steered":true}}]}"#.utf8).write(to: file)
        let legacy = store.loadSession(sessionID: "session")
        #expect(legacy.entries.map(\.id) == ["user:1"])
        #expect(legacy.entries.first?.record.origin(text: "message") == .steered)
        #expect(legacy.entries.first?.record.fleetResultID == nil)
        #expect(legacy.entries.first?.record.operationID == nil)
        #expect(legacy.questions.isEmpty)
    }

    @Test func aRestartedThreadRestoresTheFleetResultIDAndTheSend() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID(), operation = UUID()
        let store = ThreadOriginStore(directory: dir)
        var record = ThreadOriginStore.Record()
        record.fleetResultID = id
        record.operationID = operation
        store.save(sessionID: "stub-session", records: [("user:1733234567890", record)],
                   generation: store.loadSession(sessionID: "stub-session").generation)
        store.flush()

        let reloaded = try Thread(originStore: ThreadOriginStore(directory: dir))
        defer { reloaded.stop() }
        let snapshot = try await reloaded.ready()
        let row = try #require(snapshot.messages.first { $0.entryID == "user:1733234567890" })
        #expect(row.fleetResultID == id && row.blocks.first?.text == "Hello!")
        #expect(row.operationID == operation, "the send an earlier run delivered, kept past the restart")
    }

    /// A send this host delivered is saved with its message's origin, so the next run's history still names it.
    @Test func aDeliveredSendIsSavedWithItsMessage() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let t = try Thread(originStore: store)
        defer { t.stop() }
        let s = try await t.ready()
        let id = UUID()
        #expect(await t.request(.send(expectedSessionID: s.piSessionID, generation: s.generation, operationID: id,
                                      text: "hello", delivery: .followUp, images: nil)) == .accepted(operationID: id))
        try await eventually("the send saved with its user message") {
            store.flush()
            return ThreadOriginStore(directory: dir).loadSession(sessionID: "stub-session").entries.contains { $0.record.operationID == id }
        }
    }

    @Test func metadataOnlyChangeDoesNotRefuseAnOriginsSave() throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let url = dir.appendingPathComponent("session.json")
        try Data(#"{"version":1,"entries":[{"id":"old","record":{"steered":true}}]}"#.utf8).write(to: url)
        let before = store.loadSession(sessionID: "session")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
        store.save(sessionID: "session", records: before.entries + [("new", .init(command: "/new"))],
                   generation: before.generation)
        store.flush()
        #expect(ThreadOriginStore(directory: dir).loadSession(sessionID: "session").entries.map(\.id) == ["old", "new"])
    }

    @Test func refreshRetriesATransientReadFailureWithoutAFileChange() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try Self.retryAfterDescriptorExhaustion() }
        }
    }

    private static func retryAfterDescriptorExhaustion() throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let url = dir.appendingPathComponent("session.json")
        try Data(#"{"version":1,"entries":[{"id":"old","record":{"steered":true}}]}"#.utf8).write(to: url)
        let blocked: ThreadOriginStore.Snapshot
        do {
            // The exit test owns its descriptor table. stat still succeeds when open fails.
            var limit = rlimit()
            try #require(getrlimit(RLIMIT_NOFILE, &limit) == 0)
            var reduced = limit
            reduced.rlim_cur = min(64, limit.rlim_cur)
            try #require(setrlimit(RLIMIT_NOFILE, &reduced) == 0)
            defer { _ = setrlimit(RLIMIT_NOFILE, &limit) }
            let source = open("/dev/null", O_RDONLY)
            try #require(source >= 0)
            var held = [source]
            defer { held.forEach { _ = close($0) } }
            while case let fd = dup(source), fd >= 0 { held.append(fd) }
            let exhausted = errno == EMFILE
            try #require(exhausted)
            blocked = store.loadSession(sessionID: "session")
        }
        try #require(blocked.problem?.contains("The file could not be read.") == true)
        let refreshed = store.loadSession(sessionID: "session")
        #expect(refreshed.problem == nil)
        #expect(refreshed.entries.map(\.id) == ["old"])
    }

    @Test(.timeLimit(.minutes(1))) func threadSnapshotNamesDamageAndClearsOnRepair() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let t = try Thread(originStore: store)
        defer { t.stop() }
        _ = try await t.ready()
        let url = dir.appendingPathComponent("stub-session.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url, options: .atomic)
        let bad = try await t.snapshot()
        let encoded = try JSONEncoder().encode(bad)
        let wire = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let warning = try #require(wire["originsProblem"] as? String)
        #expect(warning.contains(url.path) && warning.contains("Invalid thread history JSON"))
        #expect(warning.contains("restore a known-good backup"))
        #expect(try Data(contentsOf: url) == damaged)
        try Data(#"{"version":1,"entries":[],"questions":[{"id":"backup","endedAt":2,"record":{"kind":"input","question":"Which one?","answer":"This one","outcome":"answered","askedAt":1}}]}"#.utf8)
            .write(to: url, options: .atomic)
        try await eventually("the recovered answer to reach the transcript") {
            let recovered = try await t.snapshot()
            let repaired = try JSONSerialization.jsonObject(with: JSONEncoder().encode(recovered)) as? [String: Any]
            return repaired?["originsProblem"] == nil && recovered.messages.contains { $0.question?.answer == "This one" }
        }
    }

    @Test func aDamagedThreadRefusesWritesAndTheNextEditUsesTheRecoveredHistory() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        let affected = try Thread(originStore: store)
        defer { affected.stop() }
        let healthy = try Thread(env: ["STUB_PI_SESSION_ID": "other-session"], originStore: store)
        defer { healthy.stop() }
        let affectedReady = try await affected.ready()
        let healthyReady = try await healthy.ready()
        #expect(affectedReady.piSessionID != healthyReady.piSessionID)
        let url = dir.appendingPathComponent("stub-session.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url, options: .atomic)

        affected.queue.sync { affected.state.recordReferences(["unsaved-ref"], entryID: "user:1") }
        healthy.queue.sync { healthy.state.recordCommand("/healthy", entryID: "user:2") }
        store.flush()
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try await affected.snapshot().originsProblem?.contains(url.path) == true)
        #expect(try await healthy.snapshot().originsProblem == nil)
        #expect(ThreadOriginStore(directory: dir).loadSession(sessionID: "other-session").entries.map(\.record.command) == ["/healthy"])

        let backup = #"{"version":1,"entries":[{"id":"user:1","record":{"references":["backup-ref"]}}],"questions":[{"id":"backup","endedAt":2,"record":{"kind":"input","question":"Which one?","answer":"This one","outcome":"answered","askedAt":1}}]}"#
        try Data(backup.utf8).write(to: url, options: .atomic)
        // Don't refresh first. The save itself must discover the repair and keep only the new edit.
        affected.queue.sync { affected.state.recordCommand("/after-repair", entryID: "user:1") }
        store.flush()
        let persisted = ThreadOriginStore(directory: dir).loadSession(sessionID: "stub-session")
        #expect(persisted.entries.map(\.record) == [.init(references: ["backup-ref"], command: "/after-repair")])
        #expect(persisted.questions.map(\.record.answer) == ["This one"])
        try await eventually("the repaired history to reach the thread") {
            let snapshot = try await affected.snapshot()
            return snapshot.originsProblem == nil && snapshot.messages.contains { $0.question?.answer == "This one" }
        }
        #expect(affected.queue.sync { affected.state.origins["user:1"] } == persisted.entries.first?.record)
    }

    @Test func theNextOriginsWritePersistsAnEditThatFailedToWrite() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stub-session.json")
        let original = Data(#"{"version":1,"entries":[]}"#.utf8)
        try original.write(to: url)
        let store = ThreadOriginStore(directory: dir)
        let t = try Thread(originStore: store)
        defer { t.stop() }
        _ = try await t.ready()

        do {
            // Leave the file readable but prevent atomic replacement in its directory.
            try #require(chmod(dir.path, 0o500) == 0)
            defer { _ = chmod(dir.path, 0o700) }
            t.queue.sync { t.state.recordReferences(["first-ref"], entryID: "user:1") }
            store.flush()
            #expect(try Data(contentsOf: url) == original)
            #expect(try await t.snapshot().originsProblem == nil)
        }

        t.queue.sync { t.state.recordCommand("/second", entryID: "user:1") }
        store.flush()
        let persisted = ThreadOriginStore(directory: dir).loadSession(sessionID: "stub-session").entries
        #expect(persisted.map(\.record) == [.init(references: ["first-ref"], command: "/second")])
    }

    @Test func damageRefusalsAreLoggedOncePerEpisode() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try Self.checkDamageRefusalLog() }
        }
    }

    private static func checkDamageRefusalLog() throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        ShepherdLog.persistHostLog(in: dir)
        let url = dir.appendingPathComponent("session.json")
        let log = dir.appendingPathComponent("host.log")
        let store = ThreadOriginStore(directory: dir)
        for episode in 1...2 {
            try Data("{".utf8).write(to: url, options: .atomic)
            let damaged = store.loadSession(sessionID: "session")
            for id in ["first", "second"] {
                store.update(sessionID: "session", change: .origin(id: id) { $0.command = "/refused" },
                             generation: damaged.generation) { _ in }
            }
            store.flush()
            let refusals = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
                .filter { $0.contains("Thread history metadata write refused at \(url.path): the saved history is unreadable.") }
            #expect(refusals.count == episode)
            try Data(#"{"version":1,"entries":[]}"#.utf8).write(to: url, options: .atomic)
            try #require(store.loadSession(sessionID: "session").problem == nil)
        }
    }

    @Test func startupQuestionsWinCollisionsWithinTheLimitAndDoNotLeakAcrossSessions() async throws {
        let dir = try makeScratchDirectory("origins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ThreadOriginStore(directory: dir)
        defer { store.flush() }
        let older = ThreadOriginStore.Record(command: "/older")
        let middle = ThreadOriginStore.Record(references: ["reference"], command: "/middle")
        let winner = ThreadOriginStore.Record(command: "/winner")
        let saved = (0..<ThreadOriginStore.questionLimit).map {
            ThreadOriginStore.Question(id: "q-\($0)", record: NativeQuestionRecord(kind: .confirm, question: "Saved \($0)",
                confirmed: false, outcome: .answered, askedAt: Double($0)), endedAt: Double($0 + 1))
        }
        store.save(sessionID: "stub-session", records: [("duplicate", older), ("middle", middle), ("duplicate", winner)],
                   questions: saved, generation: store.loadSession(sessionID: "stub-session").generation)
        let otherQuestion = ThreadOriginStore.Question(id: "q-128", record: NativeQuestionRecord(kind: .confirm,
            question: "Other session", confirmed: false, outcome: .answered, askedAt: 1), endedAt: 2)
        store.save(sessionID: "stub-session-2", records: [("other", middle)], questions: [otherQuestion],
                   generation: store.loadSession(sessionID: "stub-session-2").generation)
        store.flush()
        let combined = store.loadSession(sessionID: "stub-session")
        #expect(combined.entries.map(\.id) == ["duplicate", "middle", "duplicate"])
        #expect(combined.entries.map(\.record) == [older, middle, winner])
        #expect(combined.questions == saved)
        #expect(store.loadSession(sessionID: "stub-session").entries.map(\.record) == combined.entries.map(\.record))
        #expect(store.loadSession(sessionID: "stub-session").questions == combined.questions)

        let t = try Thread(bootstrap: false, originStore: store)
        defer { t.stop() }
        // Both answers arrive before get_state reveals the session's persisted records.
        for id in ["q-128", "startup-new"] {
            try await t.feed("{\"type\":\"extension_ui_request\",\"id\":\"\(id)\",\"method\":\"confirm\",\"title\":\"Startup permission\"}")
            let snapshot = try await t.snapshot()
            let operation = UUID()
            #expect(await t.request(.answer(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
                operationID: operation, dialogID: id, answer: .confirm(value: true))) == .accepted(operationID: operation))
        }
        let startup = t.queue.sync { t.state.questions }
        #expect(startup.map(\.id) == ["q-128", "startup-new"])
        let response: Result<RPCResponse, RPCError> = await withCheckedContinuation { continuation in
            t.queue.async { t.state.refreshState { continuation.resume(returning: $0) } }
        }
        #expect(try response.get().success)
        let expected = Array(saved.dropFirst().filter { $0.id != "q-128" }) + startup
        t.queue.sync {
            #expect(t.state.piSessionID == "stub-session")
            #expect(t.state.originOrder == ["duplicate", "middle", "duplicate"])
            #expect(t.state.origins == ["duplicate": winner, "middle": middle])
            #expect(t.state.questions == expected)
            #expect(t.state.questions.count == ThreadOriginStore.questionLimit)
        }
        store.flush()
        #expect(store.loadSession(sessionID: "stub-session").questions == expected, "startup answers are persisted after the merge")

        let switched: Result<RPCResponse, RPCError> = await withCheckedContinuation { continuation in
            t.queue.async { t.session.request(.prompt(message: "newsession", streamingBehavior: .steer)) { continuation.resume(returning: $0) } }
        }
        #expect(try switched.get().success)
        try await eventually("the next session's origins and questions to load") {
            t.queue.sync { t.state.piSessionID == "stub-session-2" && t.state.isServable }
        }
        t.queue.sync {
            #expect(t.state.originOrder == ["other"])
            #expect(t.state.origins == ["other": middle])
            #expect(t.state.questions == [otherQuestion], "a matching ID in the next session must not retain the startup answer")
        }
    }

    @Test func oldSettleCaptureCannotMarkANewerTurnSettled() async throws {
        let thread = try Thread(bootstrap: false)
        defer { thread.stop() }
        let pending = Locked<(() -> Void)?>(nil)
        thread.queue.sync { thread.state.captureSettledTurn = { finish in pending.withValue { $0 = finish } } }
        try await thread.feed(#"{"type":"agent_start"}"#, #"{"type":"agent_settled"}"#, #"{"type":"agent_start"}"#)
        thread.queue.sync {
            pending.current?()
            #expect(!thread.state.actualTurnSettled)
        }
    }

    @Test func skillEventsCoalesceWhileBusyRefreshOnSettleAndDoNothingWhileIdle() async throws {
        let scratch = try makeScratchDirectory("refresh-events")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let log = scratch.appendingPathComponent("stdin.jsonl")
        let thread = try Thread(env: ["STUB_PI_LOG": log.path])
        defer { thread.stop() }
        _ = try await thread.ready()
        func barrier() async throws {
            let reply: Result<RPCResponse, RPCError> = await withCheckedContinuation { continuation in
                thread.queue.async { thread.session.request(.getState) { continuation.resume(returning: $0) } }
            }
            #expect(try reply.get().success)
        }
        func refreshes() throws -> Int {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("refresh_skills") }.count
        }
        try await thread.feed(#"{"type":"agent_start"}"#)
        for _ in 0..<5 { try await thread.feed(#"{"type":"skills_changed"}"#) }
        try await barrier()
        #expect(try refreshes() == 0)
        try await thread.feed(#"{"type":"agent_settled"}"#)
        try await barrier()
        #expect(try refreshes() == 1)
        for _ in 0..<10 { thread.queue.async { thread.state.refreshSkillsIfIdle() } }
        try await barrier()
        #expect(try refreshes() == 1)
    }

    @Test func aLostRefreshReplyReconcilesCommandsEvenWhenTheNextRefreshIsUnchanged() async throws {
        let thread = try Thread(env: ["STUB_PI_SKILL_REFRESH_LOST_REPLY": "1", "STUB_PI_SKILL_COMMANDS_FAIL_ONCE": "1"])
        defer { thread.stop() }
        let initial = try await thread.ready()
        #expect(initial.commands?.contains { $0.name == "skill:recovered" } == false)
        try await thread.feed(#"{"type":"skills_changed"}"#)
        try await eventually("the unchanged refresh to reconcile the command list") {
            try await thread.snapshot().commands?.contains { $0.name == "skill:recovered" } == true
        }
        #expect(try await thread.snapshot().piSessionID == initial.piSessionID)
    }

    @Test func skillRefreshStopsAfterThreeFailuresWithoutBreakingTheThread() async throws {
        let scratch = try makeScratchDirectory("refresh-bound")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let log = scratch.appendingPathComponent("stdin.jsonl")
        let thread = try Thread(env: ["STUB_PI_SKILL_REFRESH_FAIL": "1", "STUB_PI_LOG": log.path])
        defer { thread.stop() }
        _ = try await thread.ready()
        try await thread.feed(#"{"type":"skills_changed"}"#)
        try await eventually("the refresh failure limit") {
            await withCheckedContinuation { continuation in
                thread.queue.async { continuation.resume(returning: thread.state.skillRefreshFailures == 3) }
            }
        }
        let reply: Result<RPCResponse, RPCError> = await withCheckedContinuation { continuation in
            thread.queue.async {
                thread.state.refreshSkillsIfIdle()
                thread.session.request(.getState) { continuation.resume(returning: $0) }
            }
        }
        #expect(try reply.get().success)
        let records = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(records.filter { $0.contains("refresh_skills") }.count == 3)
        #expect(try await thread.snapshot().startProblem == nil)
    }

    @Test func stopPausesTheQueueBeforePiCanSettle() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        let queued = UUID()
        let abort = NativeThreadRequest.abort(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID())
        let stopped: NativeThreadSnapshot? = await withCheckedContinuation { continuation in
            t.queue.async {
                t.state.handle(.agentStart)
                t.state.send(id: queued, text: "tools:0 must wait", delivery: .followUp, images: []) { _ in }
                t.state.handle(abort) { _ in }
                // pi settles before the outstanding clear_queue response reaches the host.
                t.state.handle(.agentSettled)
                t.state.handle(.snapshot()) { continuation.resume(returning: $0.snapshotValue) }
            }
        }
        #expect(stopped?.queue?.paused == true)
        #expect(stopped?.queue?.items.map(\.id) == [queued])
        #expect(stopped?.provisional.isEmpty == true, "Stop must not dispatch the next turn")
    }

    // MARK: - Bootstrap and revisions

    @Test func recoveryStateAndPendingRunningChangeSnapshotRevision() async throws {
        let t = try Thread()
        defer { t.stop() }
        let before = try await t.ready()
        await withCheckedContinuation { done in
            t.queue.async {
                t.state.checkpointRecovery = NativeCheckpointRecovery(version: 1, checkpoint: NativeRecoveryCheckpoint(token: "new-token", failedEntryID: "failed"))
                t.state.commit()
                done.resume()
            }
        }
        let changed = try #require(await t.request(.snapshot(afterRevision: before.revision)).snapshotValue)
        #expect(changed.revision > before.revision && changed.checkpointRecovery?.checkpoint?.token == "new-token")
        await withCheckedContinuation { done in
            t.queue.async { t.state.retryDispatch = UUID(); t.state.commit(); done.resume() }
        }
        let pending = try #require(await t.request(.snapshot(afterRevision: changed.revision)).snapshotValue)
        #expect(pending.revision > changed.revision && pending.running)
        await withCheckedContinuation { done in
            t.queue.async { t.state.retryDispatch = nil; t.state.commit(); done.resume() }
        }
        let idle = try #require(await t.request(.snapshot(afterRevision: pending.revision)).snapshotValue)
        #expect(idle.revision > pending.revision && !idle.running)
        #expect(await t.request(.snapshot(afterRevision: idle.revision)) == .unchanged(piSessionID: idle.piSessionID, generation: idle.generation, revision: idle.revision))
    }

    @Test func theBootstrapProjectsPisStateHistoryStatsAndCommands() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        #expect(s.piSessionID == "stub-session")
        #expect(UUID(uuidString: s.generation) != nil)
        #expect(s.model == "anthropic/claude-sonnet-4-20250514")
        #expect(s.thinking == "medium")
        #expect(!s.running)
        #expect(s.runtime == "rpc" && s.dialogsSupported)
        #expect(s.supportedActions == ["send", "abort", "answer", "setModel", "setThinking", "sendImages", "subagents", "queue", "compact", "designContext",
                                      "designReferences", "browserElements", "retry", "interrupt", "setServiceTier", "images", "replyImages", "questionPreview", "queueSubagent", "checkpointRecovery"])
        #expect(s.checkpointRecovery?.version == 1)
        #expect(s.queue == NativeQueue(mode: .all), "an empty queue says the host holds one")
        #expect(s.messages.map(\.entryID) == ["user:1733234567890", "assistant:1733234567891"])
        #expect(s.messages.first?.blocks == [NativeThreadBlock(kind: .text, text: "Hello!")])
        #expect(s.stats == NativeThreadStats(contextTokens: 60000, contextWindow: 200000, contextPercent: 30, totalTokens: 105000, cost: 0.45))
        #expect(s.context == NativeThreadContext(tokens: 60000, window: 200000, autoCompactAt: 200000 - 16384, autoCompact: true, keepRecent: 20000,
                                                 split: s.context?.split), "pi's total, and the mark from pi's default reserve")
        #expect(s.context?.split?.total ?? 0 > 0)
        #expect(s.commands?.map(\.name) == ["session-name", "fix-tests"])
        #expect(s.provisional.isEmpty && s.dialogs.isEmpty && s.widgets == [] && !s.clipped && s.olderCursor == nil)
    }

    /// pi lists a prompt template without its argument hint; the host reads it from the file pi
    /// names and the next snapshot carries it (SlashMenu: "/release-notes [tag]").
    @Test func aPromptTemplatesArgumentHintIsReadFromItsFile() async throws {
        let dir = try makeScratchDirectory("prompts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let template = dir.appendingPathComponent("fix-tests.md")
        try "---\ndescription: Fix failing tests\nargument-hint: \"[suite]\"\n---\nFix $1.\n".write(to: template, atomically: true, encoding: .utf8)
        let t = try Thread(env: ["STUB_PI_PROMPT_TEMPLATE": template.path])
        defer { t.stop() }
        _ = try await t.ready()
        var commands: [NativeCommand]?
        try await eventually("the template's hint to arrive") {
            commands = await t.request(.snapshot()).snapshotValue?.commands
            return commands?.contains { $0.arguments != nil } == true
        }
        #expect(commands?.map(\.arguments) == [nil, "[suite]"], "an extension command has no hint")
    }

    @Test func requestsBeforePiReportsItsSessionAreStarting() async throws {
        let t = try Thread(bootstrap: false)
        defer { t.stop() }
        #expect(await t.request(.snapshot()) == .failure(code: NativeThreadCode.starting, message: "The agent is starting."))
    }

    /// A live pi blocked before reading stdin must fail within the readiness bound, even
    /// off screen, without losing the opening prompt or duplicating it on a late answer.
    @Test(arguments: ["STUB_PI_STARTUP_GATE", "STUB_PI_HISTORY_GATE"])
    @MainActor func aLivePiHasABoundedStartAndCanStillDeliverItsOpeningPromptOnce(_ gate: String) async throws {
        let t = try Thread(bootstrap: false, env: [gate: "release-pi", "STUB_PI_LOG": "stdin.jsonl"])
        defer { t.stop() }
        if gate == "STUB_PI_HISTORY_GATE" {
            // Establish the state-only-ready case before starting the short deadline, even
            // when a loaded runner takes longer than that deadline to schedule the stub.
            let sessionID = await withCheckedContinuation { continuation in
                t.queue.async {
                    t.state.refreshState(timeout: 30) { _ in continuation.resume(returning: t.state.piSessionID) }
                }
            }
            #expect(sessionID == "stub-session")
        }
        let openingID = UUID()
        t.queue.async {
            t.state.sendOpeningPrompt("tools:0 first message", id: openingID)
        }
        let store = NativeThreadStore(startingLimit: .seconds(3600))
        let request: NativeThreadStore.Request = { await t.request($0) }
        let polling = Task { await store.run(request: request) }
        defer { polling.cancel(); store.stop() }
        try await eventuallyOnMain("the store to see startup") { store.starting }
        store.suspend()
        polling.cancel()
        // Observe startup before arming its short bound: a loaded runner may otherwise
        // schedule the observer only after the deadline, correctly skipping to failure.
        // The unchanged half-second deadline must still expire with no reader attached.
        t.queue.async { t.state.bootstrap(timeout: 0.5) }

        try await eventually("the live pi to fail readiness while hidden", timeout: .seconds(2)) { @Sendable in
            await t.request(.snapshot()).failureCode == NativeThreadCode.unavailable
        }
        let unread = await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: t.session.isAlive && t.state.unreadOpeningPrompts.first?.entry.id == openingID) }
        }
        #expect(unread, "the live process has not received the first message")
        let resumed = Task { await store.run(request: request) }
        defer { resumed.cancel() }
        try await eventuallyOnMain("the startup failure to reach the store") { store.loadError != nil }
        #expect(!store.starting && !store.ready)
        #expect(store.loadError?.contains("get_state") == (gate == "STUB_PI_STARTUP_GATE"))
        #expect(store.loadError?.contains("get_messages") == true)

        FileManager.default.createFile(atPath: t.dir.appendingPathComponent("release-pi").path, contents: nil)
        try await eventuallyOnMain("late readiness and the opening turn to reach the store") {
            store.ready && !store.running && store.stats != nil && store.snapshot?.commands != nil
                && store.messages.contains { $0.role == "assistant" && $0.blocks.contains { $0.text == "Reply to tools:0 first message" } }
        }
        #expect(store.loadError == nil && store.snapshot?.thinkingLevels != nil)
        #expect(store.messages.filter { $0.role == "user" && $0.operationID == openingID }.count == 1)
        let input = try String(contentsOf: t.dir.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        #expect(input.filter { $0?["type"] as? String == "prompt" }.count == 1)
        let beforePrompt = input.prefix { $0?["type"] as? String != "prompt" }
        #expect(beforePrompt.filter { $0?["type"] as? String == "get_state" }.count == (gate == "STUB_PI_STARTUP_GATE" ? 1 : 2), "one bootstrap state request, plus the history-only case's setup")
    }

    @Test func bootstrapMetadataCanArriveAfterTheDeadlineEvenWhenReadinessDidNotFail() async throws {
        let t = try Thread(bootstrap: false, env: ["STUB_PI_METADATA_GATE": "release-metadata"])
        defer { t.stop() }
        await withCheckedContinuation { continuation in
            t.queue.async { t.state.refreshState(timeout: 30) { _ in continuation.resume() } }
        }
        let startedAt = ContinuousClock.now
        t.queue.async { t.state.bootstrap(timeout: 1) }
        try await eventually("state and history to serve before metadata") {
            await t.request(.snapshot()).snapshotValue != nil
        }
        let ready = try await t.snapshot()
        #expect(ready.stats == nil && ready.commands == nil)
        try await eventually("the initial requests to expire") { ContinuousClock.now - startedAt > .milliseconds(1200) }
        let waiting = try await t.snapshot()
        #expect(waiting.stats == nil && waiting.commands == nil, "state and history already serve without a readiness failure")
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent("release-metadata").path, contents: nil)
        try await eventually("late bootstrap metadata to fill the ready thread") {
            let snapshot = await t.request(.snapshot()).snapshotValue
            return snapshot?.stats != nil && snapshot?.commands != nil
        }
    }

    @Test @MainActor func startupQuestionsPauseHumanTimeButBoundTheMachineAfterAnAnswer() async throws {
        let t = try Thread(bootstrap: false, env: ["STUB_PI_STARTUP_GATE": "release-pi"])
        defer { t.stop() }
        t.queue.async { t.state.bootstrap(timeout: 0.1) }
        try await t.feed(#"{"type":"extension_ui_request","id":"startup","method":"confirm","title":"Startup permission","message":"Continue?"}"#)
        let store = NativeThreadStore(startingLimit: .milliseconds(100))
        defer { store.stop() }
        let shown = Task { await store.run(request: { await t.request($0) }) }
        defer { shown.cancel() }
        try await eventuallyOnMain("the startup question") { store.supports("answer") }
        let legacy = await withCheckedContinuation { continuation in
            t.queue.async {
                t.state.handle(.snapshot(), startupDialogs: false) { continuation.resume(returning: $0) }
            }
        }
        if case .failure(let code, let message) = legacy {
            #expect(code == NativeThreadCode.unavailable && message.contains("Update Shepherd"))
        } else { Issue.record("an older client must not mistake a startup question for empty history") }
        let before = try #require(store.snapshot)
        let opening = try #require(OpeningPrompt("held", agentID: AgentID()))
        await withCheckedContinuation { continuation in
            t.queue.async {
                t.state.sendOpeningPrompt(opening.text, id: opening.operationID)
                continuation.resume()
            }
        }
        let after = try #require(await t.request(.snapshot(afterRevision: before.revision)).snapshotValue)
        #expect(after.revision > before.revision && after.provisional.contains { $0.operationID == opening.operationID })
        var disk = opening.preview()
        disk.messages = [NativeThreadMessage(entryID: "old", role: "user", blocks: [NativeThreadBlock(kind: .text, text: "saved history")])]
        disk.olderCursor = "older"
        store.preview(disk)
        let waitingAt = ContinuousClock.now
        try await eventuallyOnMain("human time beyond both startup deadlines") { ContinuousClock.now - waitingAt > .milliseconds(250) }
        await store.refresh()
        #expect(store.loadError == nil && !store.ready && store.supports("answer"))
        #expect(store.messages == disk.messages && store.olderCursor == "older")
        #expect(store.displayedMessages.contains { $0.blocks.first?.text == "held" })
        let current = try #require(store.snapshot)
        await store.answer(dialogID: "startup", sessionID: current.piSessionID, generation: current.generation, answer: .confirm(value: true))
        try await eventually("the post-answer machine deadline") { @Sendable in
            await t.request(.snapshot()).failureCode == NativeThreadCode.unavailable
        }
        try await eventuallyOnMain("the host's post-answer diagnostic to reach the store") {
            store.loadError?.contains("get_state") == true
        }
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent("release-pi").path, contents: nil)
        try await eventuallyOnMain("late readiness after answering") { store.ready && store.loadError == nil }
    }

    @Test @MainActor func hidingAStartingThreadDoesNotRestartItsPresentationDeadline() async throws {
        let t = try Thread(env: ["STUB_PI_STARTUP_GATE": "release-pi"])
        defer { t.stop() }
        let store = NativeThreadStore(startingLimit: .milliseconds(150))
        var pulls = 0
        let request: NativeThreadStore.Request = {
            let result = await t.request($0)
            pulls += 1
            return result
        }
        let polling = Task { await store.run(request: request) }
        defer { polling.cancel(); store.stop() }
        try await eventuallyOnMain("startup to begin") { store.starting }
        let hiddenAt = ContinuousClock.now
        store.suspend()
        polling.cancel()
        try await eventuallyOnMain("the presentation deadline to pass off screen") { ContinuousClock.now - hiddenAt > .milliseconds(200) }
        #expect(await t.request(.snapshot()).failureCode == NativeThreadCode.starting, "the host deadline has not expired")

        let previousPulls = pulls
        let resumed = Task { await store.run(request: request) }
        defer { resumed.cancel() }
        try await eventuallyOnMain("the first pull after showing the thread") { pulls > previousPulls }
        #expect(store.loadError?.hasPrefix("The agent has not started after") == true)
        #expect(!store.starting)
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent("release-pi").path, contents: nil)
        try await eventuallyOnMain("late readiness to clear the presentation error") { store.ready && store.loadError == nil }
    }

    @Test func anUnchangedThreadAnswersUnchanged() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        #expect(await t.request(.snapshot(afterRevision: s.revision)) == .unchanged(piSessionID: s.piSessionID, generation: s.generation, revision: s.revision))
        #expect(await t.request(.snapshot(expectedSessionID: "other")) == .failure(code: "stale_session", message: "Refresh the thread before acting."))
    }

    /// One event after its setup, and how many revisions it is worth.
    struct RevisionCase: Sendable, CustomTestStringConvertible {
        let name: String
        let setup: [String]
        let event: String
        let revisions: UInt64
        var testDescription: String { name }
    }

    private static let start = #"{"type":"agent_start"}"#
    private static let messageStart = #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#
    private static let textStart = #"{"type":"message_update","assistantMessageEvent":{"type":"text_start","contentIndex":0}}"#
    private static func textDelta(_ text: String) -> String {
        #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"\#(text)"}}"#
    }
    private static let toolStart = #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#
    private static let toolUpdate = #"{"type":"tool_execution_update","toolCallId":"c1","toolName":"bash","partialResult":{"content":[{"type":"text","text":"out"}]}}"#
    private static let queueUpdate = #"{"type":"queue_update","steering":[],"followUp":["later"]}"#
    private static let retryStart = #"{"type":"auto_retry_start","attempt":1,"maxAttempts":3,"delayMs":8000,"errorMessage":"529 overloaded"}"#

    static let revisionCases: [RevisionCase] = [
        .init(name: "an agent starting", setup: [], event: start, revisions: 1),
        .init(name: "a message starting", setup: [start], event: messageStart, revisions: 1),
        .init(name: "a text delta", setup: [start, messageStart, textStart], event: textDelta("Hi"), revisions: 1),
        .init(name: "a tool starting", setup: [start], event: toolStart, revisions: 1),
        .init(name: "a tool's output", setup: [start, toolStart], event: toolUpdate, revisions: 1),
        .init(name: "a tool ending", setup: [start, toolStart],
              event: #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[]},"isError":false}"#, revisions: 1),
        .init(name: "a dialog", setup: [], event: #"{"type":"extension_ui_request","id":"d1","method":"select","title":"Pick","options":["a"]}"#, revisions: 1),
        .init(name: "a widget", setup: [], event: #"{"type":"extension_ui_request","id":"w1","method":"setWidget","widgetKey":"k","widgetLines":["hi"]}"#, revisions: 1),
        .init(name: "a repeated queue update", setup: [queueUpdate], event: queueUpdate, revisions: 0),
        .init(name: "an unknown event", setup: [], event: #"{"type":"entry_appended","entry":{}}"#, revisions: 0),
        .init(name: "a retry starting", setup: [start], event: retryStart, revisions: 1),
        .init(name: "the retries ending", setup: [start, retryStart], event: #"{"type":"auto_retry_end","success":true,"attempt":1}"#, revisions: 1),
        .init(name: "a compaction starting", setup: [], event: #"{"type":"compaction_start","reason":"threshold"}"#, revisions: 1),
        .init(name: "an idle agent settling", setup: [], event: #"{"type":"agent_settled"}"#, revisions: 0),
        .init(name: "a repeated tool output", setup: [start, toolStart, toolUpdate], event: toolUpdate, revisions: 0),
        .init(name: "an empty text delta", setup: [start, messageStart, textStart, textDelta("Hi")], event: textDelta(""), revisions: 0),
        .init(name: "a call being named", setup: [start, messageStart, textStart], event: ToolCallStreamTests.callStart, revisions: 1),
        .init(name: "a call's path starting", setup: [start, messageStart, ToolCallStreamTests.callStart],
              event: ToolCallStreamTests.fragment(#"{"path":"sr"#), revisions: 1),
        .init(name: "more of a call's path", setup: [start, messageStart, ToolCallStreamTests.callStart, ToolCallStreamTests.fragment(#"{"path":"sr"#)],
              event: ToolCallStreamTests.fragment("c/a"), revisions: 1),
        .init(name: "an empty fragment of a call", setup: [start, messageStart, ToolCallStreamTests.callStart],
              event: ToolCallStreamTests.fragment(""), revisions: 0),
        .init(name: "the content of a call after its path",
              setup: [start, messageStart, ToolCallStreamTests.callStart, ToolCallStreamTests.fragment(#"{"path":"a","content":"x"#)],
              event: ToolCallStreamTests.fragment("yyy"), revisions: 0),
        .init(name: "a call's execution starting", setup: [start, messageStart, ToolCallStreamTests.callStart],
              event: #"{"type":"tool_execution_start","toolCallId":"call_abc","toolName":"write","args":{"path":"a"}}"#, revisions: 1),
    ]

    /// A change a snapshot would show moves the revision exactly once; an event that changes
    /// nothing leaves it, and a client polling after it hears `unchanged`.
    @Test(arguments: revisionCases)
    func eachVisibleChangeMovesTheRevisionOnceAndNothingElseDoes(_ c: RevisionCase) async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        for record in c.setup { try await t.feed(record) }
        let before = try await t.snapshot()

        try await t.feed(c.event)
        let after = try await t.snapshot()
        #expect(after.revision - before.revision == c.revisions)
        if c.revisions == 0 {
            #expect(await t.request(.snapshot(afterRevision: before.revision))
                == .unchanged(piSessionID: before.piSessionID, generation: before.generation, revision: before.revision))
        }
    }

    #if DEBUG
    /// A streamed delta changes the row's revision without rehashing growing text or tool output.
    @Test func aDeltaDoesNotRehashTheGrowingMessage() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let output = try String(decoding: JSONEncoder().encode(String(repeating: "line of build output 00\n", count: 16_384 / 24)), as: UTF8.self)
        try await t.feed(Self.start)
        for i in 0..<50 {
            try await t.feed(
                #"{"type":"tool_execution_start","toolCallId":"t\#(i)","toolName":"bash","args":{"command":"make"}}"#,
                #"{"type":"tool_execution_end","toolCallId":"t\#(i)","toolName":"bash","result":{"content":[{"type":"text","text":\#(output)}]},"isError":false}"#)
        }
        try await t.feed(Self.messageStart, Self.textStart, Self.textDelta("Hello"), Self.textDelta(" world"))
        let bytes = await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: t.state.bytesHashedByLastCommit) }
        }
        #expect(bytes == 0)
    }

    /// Snapshots size their rows once: after a delta, the next snapshot encodes only its fixed
    /// part and the message that grew, and its arithmetic is its encoded size.
    @Test func aSnapshotAfterADeltaEncodesOnlyItsFixedPartAndTheGrownMessage() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(Self.start, Self.toolStart, Self.toolUpdate, Self.messageStart, Self.textStart, Self.textDelta("Hello"))
        _ = try await t.snapshot()

        try await t.feed(Self.textDelta(" world"))
        let snapshot = try await t.snapshot()
        let (encodes, bytes) = await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: (t.state.encodesByLastSnapshot, t.state.bytesOfLastSnapshot)) }
        }
        #expect(encodes == 2)
        #expect(bytes == (try JSONEncoder().encode(snapshot).count))
        #expect(snapshot.messages.count == 2 && snapshot.provisional.count == 2)
    }

    /// Queues `texts` while pi works, as sends during a run.
    private func queue(_ texts: [String], on t: Thread, from s: NativeThreadSnapshot) async throws -> [UUID] {
        var ids: [UUID] = []
        for text in texts {
            let id = UUID()
            let result = await t.request(.send(expectedSessionID: s.piSessionID, generation: s.generation, operationID: id,
                                               text: text, delivery: .followUp, images: nil))
            #expect(result == .accepted(operationID: id))
            ids.append(id)
        }
        return ids
    }

    private func lastSnapshotBytes(_ t: Thread) async -> Int {
        await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: t.state.bytesOfLastSnapshot) }
        }
    }

    /// Neither the unchanged queue nor the growing reply is rehashed for a streamed delta.
    @Test func aDeltaBesideAQueueDoesNotRehashText() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        try await t.feed(Self.start)
        _ = try await queue((0..<3).map { "queued \($0) " + String(repeating: "and more words ", count: 256) }, on: t, from: s)
        #expect(try await t.snapshot().queue?.items.count == 3)

        try await t.feed(Self.messageStart, Self.textStart, Self.textDelta("Hello"), Self.textDelta(" world"))
        let bytes = await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: t.state.bytesHashedByLastCommit) }
        }
        #expect(bytes == 0)
    }

    /// A snapshot beside an unchanged queue reuses the queue's size: the delta's snapshot
    /// encodes its fixed part and the message it grew, never the queue's text again.
    @Test func aSnapshotAfterADeltaBesideAQueueNeverEncodesTheQueueAgain() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        try await t.feed(Self.start)
        let texts = (0..<3).map { "queued \($0) " + String(repeating: "and more words ", count: 256) }
        _ = try await queue(texts, on: t, from: s)
        try await t.feed(Self.messageStart, Self.textStart, Self.textDelta("Hello"))
        #expect(try await t.snapshot().queue?.items.count == 3)

        try await t.feed(Self.textDelta(" world"))
        let snapshot = try await t.snapshot()
        let encoded = await withCheckedContinuation { continuation in
            t.queue.async { continuation.resume(returning: t.state.bytesEncodedByLastSnapshot) }
        }
        let queued = texts.reduce(0) { $0 + $1.utf8.count }
        #expect(encoded > 0 && encoded < queued / 3, "\(encoded) bytes encoded beside \(queued) queued")
        #expect(await lastSnapshotBytes(t) == (try JSONEncoder().encode(snapshot).count))
    }

    static let queueChanges = ["queueing a message", "an edit", "a move", "a delete", "a hold", "a mode", "a clear"]

    /// Every change to the queue is a new revision, and the snapshot that shows it is sized to
    /// the byte.
    @Test(arguments: queueChanges)
    func eachQueueChangeMovesTheRevisionAndSizesItsSnapshot(_ change: String) async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        try await t.feed(Self.start)
        let ids = try await queue(["first", "second"], on: t, from: s)
        let before = try await t.snapshot()

        let action: NativeQueueAction? = switch change {
        case "an edit": .edit(id: ids[0], text: "first, edited")
        case "a move": .move(id: ids[1], index: 0)
        case "a delete": .delete(id: ids[0])
        case "a hold": .hold(id: ids[0], held: true)
        case "a mode": .setMode(mode: .oneAtATime)
        case "a clear": .clear
        default: nil
        }
        if let action {
            let id = UUID()
            #expect(await t.request(.queue(expectedSessionID: s.piSessionID, generation: s.generation, operationID: id, action: action))
                == .accepted(operationID: id))
        } else {
            _ = try await queue(["third"], on: t, from: s)
        }

        let after = try await t.snapshot()
        #expect(after.revision > before.revision)
        #expect(after.queue != before.queue)
        #expect(await lastSnapshotBytes(t) == (try JSONEncoder().encode(after).count))
    }

    /// A queue action is one revision: the change it made, or, when it changed nothing shown,
    /// the answer alone.
    @Test(arguments: [true, false])
    func aQueueActionMovesTheRevisionOnce(changes: Bool) async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        try await t.feed(Self.start)
        let ids = try await queue(["first"], on: t, from: s)
        let before = try await t.snapshot()

        let id = UUID()
        let action: NativeQueueAction = changes ? .edit(id: ids[0], text: "first, edited") : .edit(id: ids[0], text: "first")
        #expect(await t.request(.queue(expectedSessionID: s.piSessionID, generation: s.generation, operationID: id, action: action))
            == .accepted(operationID: id))
        #expect(try await t.snapshot().revision == before.revision + 1)
    }

    /// A steer pi reads leaves the queue and joins the run as a steered message: one revision,
    /// and a snapshot sized to the byte. One that picks a skill lands as the text its harness wrote for it.
    @Test(arguments: [("hang", "hang"), ("hang $tidy", "<skill name='tidy'>Sweep first.</skill> hang")])
    func aSteerLandingMovesTheRevisionOnceAndSizesItsSnapshot(_ steer: (String, String)) async throws {
        let (sent, read) = steer
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        try await t.feed(Self.start)
        let op = UUID()
        // The stub never answers "hang": the steer stays with pi, queued and not yet read.
        t.queue.async {
            t.state.handle(.send(expectedSessionID: s.piSessionID, generation: s.generation, operationID: op,
                                 text: sent, delivery: .steer, images: nil)) { _ in }
        }
        try await eventually("the steer to be handed to pi") {
            await t.request(.snapshot()).snapshotValue?.queue?.items.first?.state == .steering
        }
        try await t.feed(#"{"type":"queue_update","steering":["\#(read)"],"followUp":[]}"#)
        let before = try await t.snapshot()

        try await t.feed(#"{"type":"message_start","message":{"role":"user","content":"\#(read)","timestamp":1733234569000}}"#)
        let landed = try await t.snapshot()
        #expect(landed.revision == before.revision + 1)
        #expect(landed.queue?.items.isEmpty == true)
        let message = try #require(landed.provisional.last)
        #expect(message.origin == .steered && message.operationID == op)
        #expect(await lastSnapshotBytes(t) == (try JSONEncoder().encode(landed).count))
    }
    #endif

    // MARK: - Streaming

    @Test func deltasBuildOneProvisionalAssistantMessage() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_start","contentIndex":0}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Hel"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"lo"}}"#
        )
        let streaming = try await t.snapshot()
        #expect(streaming.provisional.map(\.entryID) == ["provisional:assistant:1"])
        #expect(streaming.provisional.first?.status == "streaming")
        #expect(streaming.provisional.first?.blocks.map(\.text) == ["Hello"])

        try await t.feed(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Hello there"}],"stopReason":"stop"}}"#)
        let ended = try await t.snapshot()
        #expect(ended.provisional.first?.status == "stop")
        #expect(ended.provisional.first?.blocks.map(\.text) == ["Hello there"])
    }

    /// Spawned mid-turn: the first event seen is a delta, and it still starts a message.
    @Test func aDeltaWithoutMessageStartStartsAProvisionalMessage() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"mid-turn"}}"#)
        #expect(try await t.snapshot().provisional.map { $0.blocks.map(\.text) } == [["mid-turn"]])
    }

    /// pi's user message joins the run where pi read it, with the id history will give it, and
    /// opens no assistant row.
    @Test func aUserMessagePiStartsJoinsTheRunWithItsHistoryID() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"user","content":"hi","timestamp":1733234567999}}"#,
            #"{"type":"message_end","message":{"role":"user","content":"hi","timestamp":1733234567999}}"#
        )
        let s = try await t.snapshot()
        #expect(s.provisional.map(\.entryID) == ["user:1733234567999"])
        #expect(s.provisional.first?.blocks == [NativeThreadBlock(kind: .text, text: "hi")])
        #expect(s.provisional.first?.origin == nil, "pi's own message, not one this host delivered")
    }

    /// Two messages pi stamps in one millisecond (two queued messages delivered together) get
    /// the ids history gives them: the second is "#1".
    @Test func userMessagesStampedInOneMillisecondKeepTheirHistoryIDs() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"user","content":"one","timestamp":1733234568000}}"#,
            #"{"type":"message_start","message":{"role":"user","content":"two","timestamp":1733234568000}}"#
        )
        #expect(try await t.snapshot().provisional.map(\.entryID) == ["user:1733234568000", "user:1733234568000#1"])
    }

    /// A run is over at agent_settled, not agent_end: pi may retry or continue in between, and
    /// until it settles a prompt needs a streaming behavior (pi refused a plain one there).
    @Test func aRunLastsUntilPiSettlesNotUntilAgentEnd() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#)
        // In the same queue turn: the stub, which is not in a run, answers the refresh that
        // agent_end asks for with isStreaming false.
        #expect(try await t.feedThenSnapshot(#"{"type":"agent_end","messages":[],"willRetry":true}"#).running)
        #expect(try await !t.feedThenSnapshot(#"{"type":"agent_settled"}"#).running)
    }

    /// pi retrying a failed request shows as the snapshot's `retry` (which try, of how many, and
    /// when it goes) until the retries end or pi settles.
    @Test func aRetryShowsUntilTheRetriesEndOrPiSettles() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let before = Date().timeIntervalSince1970 * 1000
        try await t.feed(Self.start, Self.retryStart)
        let retry = try #require(try await t.snapshot().retry)
        #expect(retry.attempt == 1 && retry.maxAttempts == 3)
        #expect(retry.retryAt >= (before + 8000).rounded(.down) && retry.retryAt <= Date().timeIntervalSince1970 * 1000 + 8001)

        try await t.feed(#"{"type":"auto_retry_end","success":false,"attempt":3,"finalError":"529 overloaded"}"#)
        #expect(try await t.snapshot().retry == nil)

        try await t.feed(Self.retryStart)
        #expect(try await t.feedThenSnapshot(#"{"type":"agent_settled"}"#).retry == nil)
    }

    /// A reply that failed carries the provider and model it went to, beside pi's error text;
    /// other replies carry neither.
    @Test func aFailedReplyCarriesItsProviderAndModel() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            Self.start,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Sure."}],"stopReason":"stop","provider":"openai","model":"gpt-5"}}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"401 Incorrect API key provided","provider":"openai","model":"gpt-5"}}"#
        )
        let rows = try await t.snapshot().provisional
        #expect(rows.count == 2)
        #expect(rows.first?.provider == nil && rows.first?.model == nil)
        #expect(rows.last?.provider == "openai" && rows.last?.model == "gpt-5")
        #expect(rows.last?.blocks.map(\.text) == ["401 Incorrect API key provided"])
    }

    /// Live rows are one list in pi's order: a steer read after a tool call sits after it, and
    /// the reply to it after that.
    @Test func liveRowsKeepPisOrderAcrossAssistantToolAndUserMessages() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Looking."}],"stopReason":"toolUse"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"c1","toolName":"bash","args":{"command":"ls"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[]},"isError":false}"#,
            #"{"type":"message_start","message":{"role":"user","content":"turn left","timestamp":1733234569000}}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Turning."}],"stopReason":"stop"}}"#
        )
        #expect(try await t.snapshot().provisional.map(\.entryID)
            == ["provisional:assistant:1", "provisional:tool:c1", "user:1733234569000", "provisional:assistant:2"])
    }

    @Test func streamingThinkingMatchesSettledTextAndResetsBetweenReplies() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[{"type":"thinking","thinking":"  Original"}]}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"\n\n\n  plan  "}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"Answer"}}"#
        )
        #expect(try await t.snapshot().provisional.last?.blocks.first(where: { $0.kind == .thinking })?.text == "Original\n\n  plan")
        try await t.feed(#"{"type":"message_update","assistantMessageEvent":{"type":"thinking_end","contentIndex":0,"content":"  Revised\n\n\n result  "}}"#)
        #expect(try await t.snapshot().provisional.last?.blocks.first(where: { $0.kind == .thinking })?.text == "Revised\n\n result")
        try await t.feed(
            #"{"type":"message_end","message":{"role":"assistant","content":[{"type":"thinking","thinking":"  Revised\n\n\n result  "},{"type":"text","text":"Answer"}],"stopReason":"stop"}}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"  Fresh reply  "}}"#
        )
        #expect(try await t.snapshot().provisional.last?.blocks.first(where: { $0.kind == .thinking })?.text == "Fresh reply")
    }

    /// "Thought for Ns": measured live, frozen once the answer starts, and carried onto the
    /// history row with the same pi timestamp after the refresh.
    @Test func thinkingTimeIsMeasuredLiveAndSurvivesIntoHistory() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"agent_start"}"#,
            #"{"type":"message_start","message":{"role":"assistant","content":[]}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_start","contentIndex":0}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"hmm"}}"#
        )
        let thinking = try #require(try await t.snapshot().provisional.first?.thinkingSeconds)
        try await t.feed(#"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"Answer"}}"#)
        let answered = try #require(try await t.snapshot().provisional.first?.thinkingSeconds)
        #expect(answered >= thinking)
        try await t.feed(#"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":" more"}}"#)
        #expect(try await t.snapshot().provisional.first?.thinkingSeconds == answered, "frozen once the answer began")

        // The stub's seeded assistant message carries this timestamp.
        try await t.feed(
            #"{"type":"message_end","message":{"role":"assistant","timestamp":1733234567891,"content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Answer more"}],"stopReason":"stop"}}"#,
            #"{"type":"agent_end","messages":[]}"#
        )
        var history: NativeThreadSnapshot?
        try await eventually("the refresh to replace the provisional row") {
            history = try await t.snapshot()
            return history?.provisional.isEmpty == true && history?.running == false
        }
        try await t.historySettled()
        history = try await t.snapshot()
        #expect(history?.messages.last?.thinkingSeconds == answered)
    }

    /// The Changes engine hears the path of every edit and write that ran, and whether it
    /// succeeded; a bash, or a call that names no path, tells it nothing.
    @Test func aSucceededEditOrWriteNamesItsPathToTheEngine() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let heard = Locked<[TurnEvent]>([])
        t.queue.sync { t.state.onTurnEvent = { event in heard.withValue { $0.append(event) } } }
        try await t.feed(
            #"{"type":"tool_execution_start","toolCallId":"e1","toolName":"edit","args":{"path":"src/a.swift","edits":[]}}"#,
            #"{"type":"tool_execution_end","toolCallId":"e1","toolName":"edit","result":{"content":[{"type":"text","text":"ok"}]},"isError":false}"#,
            #"{"type":"tool_execution_start","toolCallId":"w1","toolName":"write","args":{"path":"notes/b.md","content":"x"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"w1","toolName":"write","result":{"content":[{"type":"text","text":"denied"}]},"isError":true}"#,
            #"{"type":"tool_execution_start","toolCallId":"b1","toolName":"bash","args":{"command":"touch c.txt"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"b1","toolName":"bash","result":{"content":[{"type":"text","text":""}]},"isError":false}"#,
            #"{"type":"tool_execution_start","toolCallId":"w2","toolName":"write","args":{}}"#,
            #"{"type":"tool_execution_end","toolCallId":"w2","toolName":"write","result":{"content":[{"type":"text","text":"no path"}]},"isError":true}"#)
        #expect(heard.current == [.callStarted(id: "e1", path: "src/a.swift"), .callEnded(id: "e1", ok: true),
                                  .callStarted(id: "w1", path: "notes/b.md"), .callEnded(id: "w1", ok: false)])
    }

    @Test func toolExecutionsKeepTheirArgumentsAndStartTime() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"bash","args":{"command":"make"}}"#)
        let started = try #require(try await t.snapshot().provisional.first)
        #expect(started.entryID == "provisional:tool:call_1")
        #expect(started.role == "toolResult" && started.status == "running" && started.toolName == "bash")
        #expect(started.argumentsText == #"{"command":"make"}"#)
        let startedAt = try #require(started.startedAt)

        try await t.feed(#"{"type":"tool_execution_update","toolCallId":"call_1","toolName":"bash","partialResult":{"content":[{"type":"text","text":"building…"}]}}"#)
        let partial = try #require(try await t.snapshot().provisional.first)
        #expect(partial.blocks.map(\.text) == ["building…"])
        #expect(partial.argumentsText == #"{"command":"make"}"#, "an update without args keeps the call's arguments")
        #expect(partial.startedAt == startedAt)

        try await t.feed(#"{"type":"tool_execution_end","toolCallId":"call_1","toolName":"bash","result":{"content":[{"type":"text","text":"failed"}]},"isError":true}"#)
        let ended = try #require(try await t.snapshot().provisional.first)
        #expect(ended.status == "complete" && ended.isError == true)
        #expect(ended.startedAt == startedAt)
        #expect(ended.timestamp != nil)
    }

    /// What the fleet weighs a thread by (`FleetRoom.commandWeight`): told when a shell command starts running and when the last one ends.
    @Test func aThreadSaysWhenItStartsAndStopsRunningAShellCommand() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let heard = Locked<[Bool]>([])
        t.queue.sync { t.state.onCommandActivity = { running in heard.withValue { $0.append(running) } } }
        try await t.feed(
            #"{"type":"tool_execution_start","toolCallId":"r1","toolName":"read","args":{"path":"a"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"b1","toolName":"bash","args":{"command":"swift test"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"b2","toolName":"bash","args":{"command":"make"}}"#,
            #"{"type":"tool_execution_end","toolCallId":"b1","toolName":"bash","result":{"content":[]},"isError":false}"#)
        #expect(heard.current == [true], "a read is not a command, and a second command is not news")
        try await t.feed(#"{"type":"tool_execution_end","toolCallId":"b2","toolName":"bash","result":{"content":[]},"isError":false}"#)
        #expect(heard.current == [true, false], "the last command ending is")
        // A run that settles with a call still open ends it.
        try await t.feed(#"{"type":"tool_execution_start","toolCallId":"b3","toolName":"bash","args":{"command":"sleep 99"}}"#, #"{"type":"agent_settled"}"#)
        #expect(heard.current == [true, false, true, false])
    }

    @Test func aScriptAndItsNestedCallsHaveIndependentActivityRows() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"tool_execution_start","toolCallId":"call_1","toolName":"codemode","args":{"code":"await tools.mcp__fake__echo({})"}}"#,
            #"{"type":"tool_execution_start","toolCallId":"call_1/1","parentToolCallId":"call_1","toolName":"mcp__fake__echo","args":{"text":"x"}}"#,
            #"{"type":"tool_execution_update","toolCallId":"call_1/1","parentToolCallId":"call_1","toolName":"mcp__fake__echo","partialResult":{"content":[]}}"#,
            #"{"type":"tool_execution_end","toolCallId":"call_1/1","parentToolCallId":"call_1","toolName":"mcp__fake__echo","result":{"content":[{"type":"text","text":"echo: x"}]},"isError":false}"#)
        let running = try await t.snapshot().provisional
        #expect(running.map(\.entryID) == ["provisional:tool:call_1", "provisional:tool:call_1/1"])
        #expect(running.last?.blocks.map(\.text) == ["echo: x"])
        #expect(running.last?.argumentsText == #"{"text":"x"}"#)
        #expect(running.first?.status == "running", "the parent's own state is not the nested call's")

        try await t.feed(#"{"type":"tool_execution_end","toolCallId":"call_1","toolName":"codemode","result":{"content":[{"type":"text","text":"done"}]},"isError":false}"#)
        let ended = try await t.snapshot().provisional
        #expect(ended.map(\.entryID) == ["provisional:tool:call_1", "provisional:tool:call_1/1"])
        #expect(ended.allSatisfy { $0.status == "complete" })
    }

    /// The rows `trimLive` left out are in pi's history, so the history that lands says nothing of them.
    @Test func theRowsLeftOutOfATurnAreNoLongerClippedOnceItsHistoryLands() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        for i in 0..<(RPCThreadState.pageSize + 5) {
            try await t.feed(#"{"type":"tool_execution_start","toolCallId":"call_\#(i)","toolName":"bash"}"#)
        }
        let clipped = try await t.snapshot()
        #expect(clipped.provisional.count == RPCThreadState.pageSize)
        #expect(clipped.provisional.first?.toolCallID == "call_5")
        #expect(clipped.clips == NativeThreadClips(live: 5) && clipped.clipped, "five rows of the running turn left out, and nothing else")
        await withCheckedContinuation { continuation in
            t.queue.async { t.state.refreshMessages { _ in continuation.resume() } }
        }
        let landed = try await t.snapshot()
        #expect(!landed.clipped && landed.clips == nil)
        #expect(landed.revision > clipped.revision, "clients see the notice go")
    }

    /// A long run's ended rows are in pi's history, so dropping one fetches it mid-turn rather than
    /// hiding the row until the turn ends.
    @Test func endedRowsALongRunDropsFoldIntoHistoryWhileItRuns() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        for i in 0..<(RPCThreadState.pageSize + 5) {
            // As pi does: the call ends, then its result is saved and announced.
            let result = #"{"role":"toolResult","toolCallId":"call_\#(i)","toolName":"bash","content":[{"type":"text","text":"ok"}],"isError":false}"#
            try await t.feed(
                #"{"type":"tool_execution_start","toolCallId":"call_\#(i)","toolName":"bash"}"#,
                #"{"type":"tool_execution_end","toolCallId":"call_\#(i)","toolName":"bash","result":{"content":[{"type":"text","text":"ok"}]},"isError":false}"#,
                #"{"type":"message_start","message":\#(result)}"#,
                #"{"type":"message_end","message":\#(result)}"#)
        }
        try await eventually("the dropped rows to fold into history") {
            let s = try await t.snapshot()
            return s.clips == nil && !s.clipped && s.provisional.count < RPCThreadState.pageSize
        }
    }

    /// Active output is bounded before history fills the rest of the snapshot budget.
    @Test func largeProvisionalOutputIsClippedToTheActiveBudget() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let big = String(repeating: "x", count: 15 * 1024)
        // Not a shell tool: a running command carries too little output to fill the budget.
        for i in 0..<12 {
            try await t.feed(#"{"type":"tool_execution_update","toolCallId":"call_\#(i)","toolName":"read","partialResult":{"content":[{"type":"text","text":"\#(big)"}]}}"#)
        }
        let s = try await t.snapshot()
        #expect(s.clips == NativeThreadClips(live: 12 - s.provisional.count) && s.clipped)
        #expect(s.provisional.count < 12)
        #expect(s.provisional.last?.toolCallID == "call_11", "the newest output is what stays")
        #expect(try JSONEncoder().encode(s).count <= RPCThreadState.snapshotLimit)
    }

    // MARK: - Dialogs

    /// pi's timeout (150 ms) runs from the event, so the first look shares its queue turn: a later
    /// one, behind a busy machine, could find the dialog already gone.
    @Test func aDialogIsShownUntilItsTimeoutExpires() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let shown = try await t.feedThenSnapshot(
            #"{"type":"extension_ui_request","id":"d1","method":"input","title":"Name?","placeholder":"name","prefill":"x","timeout":150}"#)
        #expect(shown.dialogs == [
            NativeThreadDialog(id: "d1", kind: .input, title: "Name?", placeholder: "name", prefill: "x", timeout: 150),
        ])
        try await eventually("the dialog to expire") { try await t.snapshot().dialogs.isEmpty }
    }

    @Test func projectChoiceHintsNormalizeOnlyBoundedNativeInputs() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let choices = ["line\nbreak", "quote \"here\""]
        let encoded = String(decoding: try JSONEncoder().encode(choices), as: UTF8.self)
        for (payload, placeholder, expected) in [
            (encoded, "Say anything", Optional(choices)),
            (encoded, "ordinary input", nil),
            ("not JSON", "Say anything", nil),
            ("[]", "Say anything", nil),
            ("[\"same\",\"same\"]", "Say anything", nil),
            ("[\"   \"]", "Say anything", nil),
            (String(decoding: try JSONEncoder().encode((0..<17).map(String.init)), as: UTF8.self), "Say anything", nil),
            (String(decoding: try JSONEncoder().encode([String(repeating: "é", count: 129)]), as: UTF8.self), "Say anything", nil)
        ] {
            let title = "Choose?\n\nOptions:\n" + payload
            let data = try JSONSerialization.data(withJSONObject: ["type": "extension_ui_request", "id": "choice-input", "method": "input",
                                                                  "title": title, "placeholder": placeholder])
            let snapshot = try await t.feedThenSnapshot(String(decoding: data, as: UTF8.self))
            let dialog = try #require(snapshot.dialogs.first)
            #expect(dialog.kind == .input && dialog.options == expected)
            #expect(dialog.title == (expected == nil ? title : "Choose?"))
            #expect(dialog.placeholder == placeholder, "ordinary input fallback stays usable")
            if expected != nil {
                #expect(dialog.message == "1. line\nbreak\n2. quote \"here\"", "older clients can read choices above their ordinary input")
            }
        }
        // Normalization adds legacy text hints: recheck the final encoded size too.
        let largeChoices = (0..<16).map { String($0) + String(repeating: "\u{0001}", count: 254) }
        let hints = String(decoding: try JSONEncoder().encode(largeChoices), as: UTF8.self)
        let data = try JSONSerialization.data(withJSONObject: ["type": "extension_ui_request", "id": "choice-input", "method": "input",
                                                              "title": String(repeating: "q", count: 2000) + "\n\nOptions:\n" + hints,
                                                              "placeholder": "Say anything"])
        let snapshot = try await t.feedThenSnapshot(String(decoding: data, as: UTF8.self))
        #expect(snapshot.dialogs.first?.unavailable == "payload-limit")
    }

    /// AskPics: ask_user's Pictures trailer leaves the title, each picture waits for its drawing, a drawn one is served like a
    /// thread image while its question is open, and one that couldn't be drawn leaves its option without a picture.
    @Test func aQuestionsPicturesAreDrawnKeptAndServedWhileItIsOpen() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        let png = try #require(QuestionPictures.prepare(Self.solidPNG(width: 40, height: 20), crop: nil, cssWidth: nil))
        let asked = Locked<[[QuestionPictureSpec?]]>([])
        let release = Locked<(@Sendable ([Int: QuestionPictureDrawn]) -> Void)?>(nil)
        t.queue.sync {
            t.state.drawQuestionPictures = { specs, done in
                asked.withValue { $0.append(specs) }
                release.withValue { $0 = done }
            }
        }
        let options = #"["Words in the box\nThey appear as you talk","Floating pill"]"#
        let pictures = #"[{"design":"d-1","board":"A.dc.html","crop":[0,0,40,20]},{"path":"/tmp/acme-web/missing.png"}]"#
        let title = "How should the composer show dictation?\n\nOptions:\n\(options)\n\nPictures:\n\(pictures)"
        let data = try JSONSerialization.data(withJSONObject: ["type": "extension_ui_request", "id": "pics", "method": "input",
                                                              "title": title, "placeholder": "Say anything"])
        let pending = try #require(try await t.feedThenSnapshot(String(decoding: data, as: UTF8.self)).dialogs.first)
        #expect(pending.title == "How should the composer show dictation?")
        #expect(pending.options == ["Words in the box\nThey appear as you talk", "Floating pill"])
        #expect(pending.pictures == [NativeQuestionPicture(option: 1), NativeQuestionPicture(option: 2)])
        #expect(asked.current == [[QuestionPictureSpec(design: "d-1", board: "A.dc.html", crop: [0, 0, 40, 20]),
                                            QuestionPictureSpec(path: "/tmp/acme-web/missing.png")]])

        release.current?([1: png])
        var drawn: NativeQuestionPicture?
        try await eventually("the drawn picture to land") {
            let pictures = try await t.snapshot().dialogs.first?.pictures
            drawn = pictures?.first
            return pictures?.count == 1 && drawn?.imageID != nil
        }
        let picture = try #require(drawn)
        #expect(picture.design == "d-1" && picture.board == "A.dc.html")
        #expect(picture.option == 1 && picture.width == 40 && picture.height == 20 && picture.byteCount == png.png.count)
        let id = try #require(picture.imageID)
        guard case .imageChunk(let chunk) = await t.request(.image(expectedSessionID: s.piSessionID, imageID: id, offset: 0)) else {
            Issue.record("expected the picture's bytes")
            return
        }
        #expect(chunk.data == png.png && chunk.totalBytes == png.png.count && chunk.mimeType == "image/png")

        // Answered, the question takes its pictures with it.
        let answer = NativeThreadRequest.answer(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(),
                                                dialogID: "pics", answer: .input(value: "Words in the box\nThey appear as you talk"))
        _ = await t.request(answer)
        try await eventually("the question to close") { try await t.snapshot().dialogs.isEmpty }
        // The thread keeps the pick as the option's name, never the text the dock offered it as.
        var recorded: NativeQuestionRecord?
        try await eventually("the question's record") {
            let shown = try await t.snapshot()
            recorded = (shown.messages + shown.provisional).compactMap(\.question).last
            return recorded != nil
        }
        #expect(recorded?.answer == "Words in the box")
        #expect(recorded?.outcome == .answered)
        guard case .failure(let code, _) = await t.request(.image(expectedSessionID: s.piSessionID, imageID: id, offset: 0)) else {
            Issue.record("a closed question's picture is not served")
            return
        }
        #expect(code == NativeImageCode.unknown)
    }

    /// The question ask_user opens for `id` with a picture on each of its two options.
    static func pictureQuestion(_ id: String, title: String = "Which?") throws -> String {
        let options = #"["Words in the box","Floating pill"]"#
        let pictures = #"[{"design":"d-1","board":"A.dc.html"},{"design":"d-1","board":"B.dc.html"}]"#
        let data = try JSONSerialization.data(withJSONObject: ["type": "extension_ui_request", "id": id, "method": "input",
                                                              "title": "\(title)\n\nOptions:\n\(options)\n\nPictures:\n\(pictures)",
                                                              "placeholder": "Say anything"])
        return String(decoding: data, as: UTF8.self)
    }

    /// pi exits while a question's pictures are being drawn: the question keeps its words but loses its pictures, and the
    /// drawing that finishes later lands nowhere.
    @Test func aQuestionsPicturesGoWhenPiExitsAndALateDrawingIsIgnored() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let png = try #require(QuestionPictures.prepare(Self.solidPNG(width: 40, height: 20), crop: nil, cssWidth: nil))
        let release = Locked<(@Sendable ([Int: QuestionPictureDrawn]) -> Void)?>(nil)
        t.queue.sync {
            t.state.drawQuestionPictures = { _, done in release.withValue { $0 = done } }
            // As the server wires it (`SessionServer`'s `onExit`).
            t.session.onExit = { [weak state = t.state] _ in state?.questionPicturesEnd() }
        }
        let pending = try await t.feedThenSnapshot(Self.pictureQuestion("pics"))
        #expect(pending.dialogs.first?.pictures?.count == 2)
        t.queue.sync { t.session.kill() }
        try await eventually("the pictures to go with pi") { try await t.snapshot().dialogs.first.map { $0.pictures == nil } ?? true }
        release.current?([1: png, 2: png])
        // Give the late drawing its turn on the queue, then look again.
        await withCheckedContinuation { continuation in t.queue.async { t.queue.async { continuation.resume() } } }
        #expect(try await t.snapshot().dialogs.allSatisfy { $0.pictures == nil }, "a drawing that finishes after pi exited lands nowhere")
    }

    /// A question asked again under the same id replaces the first: the first one's drawing, finishing late, never fills
    /// in the second's pictures; the second's own drawing does.
    @Test func aReplacedQuestionsLateDrawingNeverLandsOnItsReplacement() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        let first = try #require(QuestionPictures.prepare(Self.solidPNG(width: 40, height: 20), crop: nil, cssWidth: nil))
        let second = try #require(QuestionPictures.prepare(Self.solidPNG(width: 30, height: 30), crop: nil, cssWidth: nil))
        let releases = Locked<[@Sendable ([Int: QuestionPictureDrawn]) -> Void]>([])
        t.queue.sync { t.state.drawQuestionPictures = { _, done in releases.withValue { $0.append(done) } } }
        _ = try await t.feedThenSnapshot(Self.pictureQuestion("pics", title: "First?"))
        let replaced = try await t.feedThenSnapshot(Self.pictureQuestion("pics", title: "Second?"))
        #expect(replaced.dialogs.map(\.title) == ["Second?"] && replaced.dialogs.first?.pictures?.allSatisfy { $0.imageID == nil } == true)
        #expect(releases.current.count == 2)

        releases.current[0]([1: first, 2: first])
        await withCheckedContinuation { continuation in t.queue.async { t.queue.async { continuation.resume() } } }
        #expect(try await t.snapshot().dialogs.first?.pictures?.allSatisfy { $0.imageID == nil } == true,
                "the first question's drawing is not the second's")

        releases.current[1]([2: second])
        var drawn: [NativeQuestionPicture]?
        try await eventually("the second question's own drawing") {
            drawn = try await t.snapshot().dialogs.first?.pictures
            return drawn?.first?.imageID != nil
        }
        let picture = try #require(drawn?.first)
        #expect(drawn?.count == 1 && picture.option == 2 && picture.width == 30)
        guard case .imageChunk(let chunk) = await t.request(.image(expectedSessionID: s.piSessionID, imageID: picture.imageID!, offset: 0)) else {
            Issue.record("expected the second question's picture")
            return
        }
        #expect(chunk.data == second.png)
    }

    static func solidPNG(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test func anOversizedDialogIsShownUnavailableAndCannotBeAnswered() async throws {
        let t = try Thread()
        defer { t.stop() }
        let s = try await t.ready()
        let huge = String(repeating: "m", count: RPCThreadState.dialogBytes)
        try await t.feed(#"{"type":"extension_ui_request","id":"big","method":"editor","title":"Edit","prefill":"\#(huge)"}"#)
        let shown = try await t.snapshot()
        #expect(shown.dialogs == [NativeThreadDialog(id: "big", kind: .editor, title: "Dialog too large for native thread", unavailable: "payload-limit")])
        #expect(!shown.clipped && shown.clips == nil, "the dock says a question is too large; the thread says nothing")

        let answer = NativeThreadRequest.answer(expectedSessionID: s.piSessionID, generation: s.generation, operationID: UUID(),
                                                dialogID: "big", answer: .editor(value: "x"))
        #expect(await t.request(answer).failureCode == "dialog_unavailable")
    }

    @Test func atMostEightDialogsAreSent() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        for i in 0..<10 {
            try await t.feed(#"{"type":"extension_ui_request","id":"d\#(i)","method":"confirm","title":"Q\#(i)"}"#)
        }
        #expect(try await t.snapshot().dialogs.map(\.id) == (0..<RPCThreadState.dialogLimit).map { "d\($0)" })
    }

    // MARK: - Widgets

    @Test func widgetsShowTextWithoutANSIAndClearByKey() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"extension_ui_request","id":"w","method":"setWidget","widgetKey":"plan","widgetLines":["\u001b[1mStep 1\u001b[22m","Step 2"]}"#)
        #expect(try await t.snapshot().widgets == [NativeThreadWidget(namespace: "pi", key: "plan", kind: .text, text: "Step 1\nStep 2")])

        try await t.feed(#"{"type":"extension_ui_request","id":"w","method":"setWidget","widgetKey":"plan"}"#)
        #expect(try await t.snapshot().widgets == [])
    }

    /// Footer chrome, toasts, titles, and machine payloads meant for an extension's own TUI
    /// component are not conversation content.
    @Test func statusToastsTitlesAndMachineWidgetsAreNotShown() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(
            #"{"type":"extension_ui_request","id":"1","method":"setStatus","statusKey":"build","statusText":"ok"}"#,
            #"{"type":"extension_ui_request","id":"2","method":"notify","message":"loaded","notifyType":"info"}"#,
            #"{"type":"extension_ui_request","id":"3","method":"setTitle","title":"pi"}"#,
            #"{"type":"extension_ui_request","id":"4","method":"setWidget","widgetKey":"m","widgetLines":["MACHINE_SNAPSHOT:{\"kind\":\"snapshot\"}"]}"#
        )
        #expect(try await t.snapshot().widgets == [])
    }

    /// A running hook's status message is the thread's live line: keyed by
    /// `shepherd.hook`, cleared by an empty status or the turn settling, and only while pi works.
    @Test func aRunningHooksStatusShowsUntilItClearsOrTheTurnSettles() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        try await t.feed(#"{"type":"agent_start"}"#,
                         #"{"type":"extension_ui_request","id":"1","method":"setStatus","statusKey":"shepherd.hook","statusText":"Checking the path"}"#)
        #expect(try await t.snapshot().hookStatus == "Checking the path")
        try await t.feed(#"{"type":"extension_ui_request","id":"2","method":"setStatus","statusKey":"shepherd.hook"}"#)
        #expect(try await t.snapshot().hookStatus == nil)
        try await t.feed(#"{"type":"extension_ui_request","id":"3","method":"setStatus","statusKey":"other","statusText":"ok"}"#,
                         #"{"type":"extension_ui_request","id":"4","method":"setStatus","statusKey":"shepherd.hook","statusText":"Formatting"}"#)
        #expect(try await t.snapshot().hookStatus == "Formatting")
        try await t.feed(#"{"type":"agent_settled"}"#)
        #expect(try await t.snapshot().hookStatus == nil)
    }

    @Test func widgetsOverTheirLimitsAreDropped() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let longKey = String(repeating: "k", count: 129)
        let longText = String(repeating: "t", count: RPCThreadState.widgetTextBytes + 1)
        try await t.feed(
            #"{"type":"extension_ui_request","id":"1","method":"setWidget","widgetKey":"\#(longKey)","widgetLines":["x"]}"#,
            #"{"type":"extension_ui_request","id":"2","method":"setWidget","widgetKey":"long","widgetLines":["\#(longText)"]}"#
        )
        #expect(try await t.snapshot().widgets == [])

        for i in 0..<(RPCThreadState.widgetItems + 1) {
            try await t.feed(#"{"type":"extension_ui_request","id":"w","method":"setWidget","widgetKey":"w\#(i)","widgetLines":["item"]}"#)
        }
        #expect(try await t.snapshot().widgets?.count == RPCThreadState.widgetItems)
    }

    @Test func widgetsAreBoundedByAnAggregateBudget() async throws {
        let t = try Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let text = String(repeating: "a", count: 4000)
        for i in 0..<9 {
            try await t.feed(#"{"type":"extension_ui_request","id":"w","method":"setWidget","widgetKey":"w\#(i)","widgetLines":["\#(text)"]}"#)
        }
        let widgets = try #require(try await t.snapshot().widgets)
        #expect(widgets.count == 8, "the ninth would exceed \(RPCThreadState.widgetAggregateBytes) bytes")
        #expect(try JSONEncoder().encode(widgets).count <= RPCThreadState.widgetAggregateBytes)
    }
}
