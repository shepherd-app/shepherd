import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The engine `python3 scripts/pi_engine.py stage` leaves in the repository, as CI stages it.
enum StagedPiEngine {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let found: (package: URL, node: URL)? = {
        let staged = repository.appendingPathComponent(".build/pi-engine")
        let package = staged.appendingPathComponent("Resources/pi-engine"), node = staged.appendingPathComponent("Helpers/node")
        guard FileManager.default.fileExists(atPath: package.appendingPathComponent("dist/extensions/mcp/runtime.js").path),
              FileManager.default.isExecutableFile(atPath: node.path) else { return nil }
        return (package, node)
    }()
}

/// Goal loops reading and acting on outside services through MCP, on a real server: the trigger
/// clock polls stand-in MCP servers through pi's own MCP runtime (the staged engine, as the app
/// ships it), new items land in the loop's inbox and start a cycle, and step threads run the stub pi
/// with only the loop's servers. Two servers shaped like different services (a team chat on stdio,
/// an issue tracker over HTTP) go through the same code: nothing is service-specific.
///
/// Needs the staged engine (`python3 scripts/pi_engine.py stage`), as CI stages it.
@Suite("Loop MCP sources on the server", .mainActorExclusive,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
@MainActor
struct LoopMCPServerTests {
    static let repository = StagedPiEngine.repository
    static let engine = StagedPiEngine.found
    static let fixtures = repository.appendingPathComponent("Tests/Extensions/fixtures")

    /// A pi home whose `mcp.json` names `servers`, and the trigger source that calls them through it.
    static func source(_ dir: URL, servers: [String: Any]) throws -> AutomationTriggers.Source {
        let engine = try #require(Self.engine)
        let home = dir.appendingPathComponent("pi")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["mcpServers": servers]).write(to: home.appendingPathComponent("mcp.json"))
        let pi = PiSetup(engine: PiEngine(command: ["/usr/bin/false"], packageDirectory: engine.package.path, version: "test",
                                          node: .executable(engine.node.path)),
                         home: home, userHome: dir.path)
        var source = ScratchServer.noGitHub
        source.callMCP = LoopMCP.bridge(pi)
        return source
    }

    /// Serves automations with MCP on for step threads, each thread's stdin logged to `log`.
    func serve(_ h: ScratchServer, log: URL) {
        var settings = AgentLaunchSettings()
        settings.childEnvironment = ["STUB_PI_LOG": log.path]
        let hosting = h.server.headlessAutomationHosting(launch: { settings }, mcp: { _, _, _, _, _ in
            MCPLaunch(extensions: MCPLaunch.builtIns, environment: [:])
        }, defaults: {
            AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                       worktreeFetchBeforeCreate: false, projectsEnabled: false, loopsEnabled: true)
        })
        h.server.serveAutomations(hosting)
    }

    /// Polls the loop's sources now: Resume makes them due at once, instead of after their interval.
    func poll(_ automation: Automation, on h: ScratchServer) async throws {
        let triggers = h.server.automationTriggers
        let before = await triggers.status(of: automation).sources?.first?.lastPolledAt
        try await triggers.pause(automation.id)
        try await triggers.resume(automation.id)
        try await eventually("a poll") { @Sendable in
            await triggers.tick()
            return await triggers.status(of: automation).sources?.first?.lastPolledAt != before
        }
    }

    /// Ticks until the loop's sources have polled once: serving installs the trigger clock's loop host in a task.
    func firstPoll(_ automation: Automation, on h: ScratchServer) async throws {
        let triggers = h.server.automationTriggers
        try await eventually("the first poll") { @Sendable in
            await triggers.tick()
            return await triggers.status(of: automation).sources?.first?.lastPolledAt != nil
        }
    }

    func steps(_ step: LoopStep, of automation: Automation, on h: ScratchServer) -> [Agent] {
        h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id && $0.automationOrigin?.loopStep?.step == step }
    }

    func cycles(_ automation: Automation, on h: ScratchServer) async throws -> [LoopCycle] {
        try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
    }

    func inbox(_ automation: Automation, on h: ScratchServer) async -> [String] {
        // Each signal's first line says where it came from.
        await h.server.enqueueValue { @Sendable in h.server.loopStore.inbox(automation.id).map { String($0.text.prefix { $0 != "\n" }) } }
    }

    func ask(_ message: ExtensionMessage, on h: ScratchServer) async throws -> ExtensionReply {
        let path = h.socketPath
        return try await Task.detached {
            let client = try ExtensionClient(path: path)
            defer { client.closeConnection() }
            try client.send(message)
            return try client.readReply()
        }.value
    }

    func launch(of id: AgentID) -> StubPi.Launch? {
        StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }
    }

    /// The opening prompts the step threads were sent, oldest first.
    nonisolated static func prompts(_ log: URL) -> [String] {
        guard let data = try? Data(contentsOf: log) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            return record?["type"] as? String == "prompt" ? record?["message"] as? String : nil
        }
    }

    static func write(_ value: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: value).write(to: url)
    }

    /// Acceptance A: a team-chat-like server. A noise message starts a cycle whose Suggest finds nothing,
    /// so nothing is built; a bug report starts one that reaches Pick and builds, told to reply through
    /// the chat server, with only that server in its scope and a cheap model for Suggest.
    @Test func chatMessagesStartCyclesThatTriageThemAndBuildRepliesThroughTheChat() async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("loop-chat")
        defer { try? FileManager.default.removeItem(at: dir) }
        let messages = dir.appendingPathComponent("messages.json")
        let hourAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let now = { ISO8601DateFormatter().string(from: Date()) }
        try Self.write(["messages": [["ts": "1001.1", "at": hourAgo, "user": "ana", "text": "deploy done"]], "replies": []], to: messages)
        let node = try #require(Self.engine).node.path
        let h = try ScratchServer(triggerSource: Self.source(dir, servers: [
            "team-chat": ["command": node, "args": [Self.fixtures.appendingPathComponent("loop-messages-mcp.mjs").path],
                          "env": ["LOOP_MESSAGES_FILE": messages.path]],
            "pager": ["command": node, "args": [Self.fixtures.appendingPathComponent("loop-messages-mcp.mjs").path]],
        ]))
        defer { h.stop() }
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-shop", path: repo.path))
        let source = LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages", arguments: #"{"since":"{{since}}"}"#),
                                   items: "messages", id: "ts")
        let automation = Automation(name: "Chat bugs", prompt: "Fix the bugs people report in #bugs.", cwd: repo.path,
                                    loop: LoopSpec(goal: "Bugs reported in #bugs get a fix", signals: [.mcp(source)], mcpServers: ["team-chat"],
                                                   onSignal: true, stepModels: LoopStepModels(suggest: LoopStepModel(model: "stub/model-b", thinking: .low))))
        #expect(automation.loopValidationError == nil)
        try await h.server.addAutomation(automation)
        let log = dir.appendingPathComponent("stdin.jsonl")
        serve(h, log: log)

        // The first poll learns what is there: nothing starts. (Ticks until serving has installed the loop host.)
        try await firstPoll(automation, on: h)
        #expect(await inbox(automation, on: h).isEmpty)
        #expect(try await cycles(automation, on: h).isEmpty)
        #expect(await h.server.automationTriggers.status(of: automation).sources?.first?.seen == 1)

        // Noise: a cycle triages it, and Suggest finding nothing ends it before anything is built.
        try Self.write(["messages": [["ts": "1001.1", "at": hourAgo, "user": "ana", "text": "deploy done"],
                                     ["ts": "1002.1", "at": now(), "user": "ben", "text": "lunch anyone?"]], "replies": []], to: messages)
        try await poll(automation, on: h)
        #expect(await inbox(automation, on: h) == ["team-chat search_messages item 1002.1:"])
        try await eventuallyOnMain("cycle 1's Suggest") { !steps(.suggest, of: automation, on: h).isEmpty }
        let triage = try #require(steps(.suggest, of: automation, on: h).first)
        try await eventuallyOnMain("its pi to launch") { launch(of: triage.id) != nil }
        let started = try #require(launch(of: triage.id))
        #expect(started.argv.contains("stub/model-b") && started.argv.contains("low"), "Suggest runs on its own model: \(started.argv)")
        #expect(started.env[LoopScopeExtension.environmentKey] == #"{"servers":["team-chat"],"writes":{"steps":["build","reflect"],"tools":[]}}"#)
        #expect(started.argv.contains { $0.hasSuffix("shepherd-loop-scope.ts") }, "the scope loads with pi's MCP")
        try await eventually("Suggest's prompt") { @Sendable in Self.prompts(log).contains { $0.contains("lunch anyone?") } }
        let triagePrompt = try #require(Self.prompts(log).first { $0.contains("lunch anyone?") })
        #expect(triagePrompt.contains("team-chat search_messages item 1002.1:\n{"), "fenced, with where it came from")
        #expect(triagePrompt.components(separatedBy: "</loop-signal>").count == 2)
        #expect(triagePrompt.contains("Only read through them in this step"))
        guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: triage.id, suggestions: []), on: h) else {
            Issue.record("Suggest's report was refused"); return
        }
        #expect(try await cycles(automation, on: h).first?.phase == .nothingToDo)

        // A bug report: a new cycle reaches Pick, and Build is told to reply in the chat.
        try Self.write(["messages": [["ts": "1002.1", "at": now(), "user": "ben", "text": "lunch anyone?"],
                                     ["ts": "1003.1", "at": now(), "user": "cy", "text": "Checkout crashes on Safari when the cart is empty"]],
                        "replies": []], to: messages)
        try await poll(automation, on: h)
        try await eventuallyOnMain("cycle 2's Suggest") { steps(.suggest, of: automation, on: h).count == 2 }
        #expect(await inbox(automation, on: h) == ["team-chat search_messages item 1003.1:", "team-chat search_messages item 1002.1:"],
                "each message once")
        let suggest = try #require(steps(.suggest, of: automation, on: h).first { $0.id != triage.id })
        try await eventually("cycle 2's Suggest prompt") { @Sendable in Self.prompts(log).contains { $0.contains("Checkout crashes on Safari") } }
        _ = try await ask(.loopSuggest(id: 2, agentID: suggest.id, suggestions: [
            LoopSuggestion(id: "x", title: "Checkout crashes on Safari with an empty cart", evidence: ["team-chat 1003.1"], impact: "A crash on checkout"),
        ]), on: h)
        try await eventuallyOnMain("Solutions") { !steps(.solutions, of: automation, on: h).isEmpty }
        let solutions = try #require(steps(.solutions, of: automation, on: h).first)
        _ = try await ask(.loopOptions(id: 3, agentID: solutions.id, options: [
            LoopOption(id: "1", suggestionID: "", letter: "", title: "Guard the empty cart in checkout", recommended: true),
            LoopOption(id: "2", suggestionID: "", letter: "", title: "Disable checkout for empty carts"),
        ]), on: h)
        let picking = try #require(try await cycles(automation, on: h).last)
        #expect(picking.number == 2 && picking.phase == .picking, "it waits for a person's pick")
        #expect(steps(.build, of: automation, on: h).isEmpty)
        try await h.server.enqueue { @Sendable in
            try h.server.loopControl(automation.id, cycleID: picking.id, revision: picking.revision, .pick(optionID: "s1-a", text: nil, by: .person))
        }
        try await eventuallyOnMain("Build") { !steps(.build, of: automation, on: h).isEmpty }
        try await eventually("Build's prompt") { @Sendable in Self.prompts(log).contains { $0.contains("Guard the empty cart in checkout") } }
        let build = try #require(Self.prompts(log).last { $0.contains("Guard the empty cart in checkout") && $0.contains("## Your step: Build") })
        #expect(build.contains("answer it there with that server's tools: reply in its thread or comment on it, and link the pull request."))
        #expect(build.contains("In this step you may also reply, comment or update through them."))
        #expect(build.contains("team-chat 1003.1"), "the item to answer, from Suggest's evidence")
    }

    /// Acceptance B: an issue-tracker-like server over HTTP, as a metric and a source, with the same
    /// code as the chat: the count is a reading that starts a cycle when it slips, new issues land
    /// in the inbox, and the cursor outlives a restart of the host.
    @Test func anIssueTrackersCountIsTheMetricAndItsNewIssuesSignalOnceAcrossARestart() async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("loop-tracker")
        defer { try? FileManager.default.removeItem(at: dir) }
        let issues = dir.appendingPathComponent("issues.json")
        let earlier = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        try Self.write(["issues": [["key": "ACME-1", "title": "Login loops", "state": "open", "updated": earlier],
                                   ["key": "ACME-2", "title": "Typo", "state": "closed", "updated": earlier]], "comments": []], to: issues)
        // The tracker serves HTTP from its own process for the whole test.
        let engine = try #require(Self.engine)
        let tracker = Process()
        tracker.executableURL = engine.node
        tracker.arguments = [Self.fixtures.appendingPathComponent("loop-tracker-mcp.mjs").path]
        tracker.environment = ["LOOP_ISSUES_FILE": issues.path]
        let input = Pipe(), output = Pipe()
        tracker.standardInput = input
        tracker.standardOutput = output
        try tracker.run()
        defer { try? input.fileHandleForWriting.close(); tracker.waitUntilExit() }
        let first = try await Task.detached { () -> Data in
            var line = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([0x0A]) { line += byte }
            return line
        }.value
        let url = try #require((JSONSerialization.jsonObject(with: first) as? [String: String])?["url"])
        let source = try Self.source(dir, servers: ["tracker": ["url": url]])

        let repo = try makeScratchRepo()
        var automation = Automation(name: "Bug backlog", prompt: "Close the bugs people file.", cwd: repo.path)
        automation.loop = LoopSpec(
            goal: "No open bugs",
            metric: LoopMetricSpec(source: .mcp(LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#), path: nil),
                                   unit: "bugs", target: 0),
            signals: [.mcp(LoopMCPSource(call: LoopMCPCall(server: "tracker", tool: "list_issues", arguments: #"{"state":"open","updatedSince":"{{since}}"}"#),
                                         items: "data.issues", id: "key"))],
            mcpServers: ["tracker"])
        #expect(automation.loopValidationError == nil)
        let log = dir.appendingPathComponent("stdin.jsonl")
        var h = try ScratchServer(triggerSource: source)
        defer { h.stop() }
        try await h.server.addSpace(Space(name: "acme-api", path: repo.path))
        try await h.server.addAutomation(automation)
        serve(h, log: log)

        try await firstPoll(automation, on: h)
        let (server, id) = (h.server, automation.id)
        let readings = await server.enqueueValue { @Sendable in server.loopStore.readings(id).map(\.value) }
        #expect(readings == [1], "1 open issue, read with no model")
        // Short of its target, it starts a cycle as any metric does.
        try await eventuallyOnMain("a cycle for the slip") { !steps(.suggest, of: automation, on: h).isEmpty }
        #expect(try await cycles(automation, on: h).first?.trigger == "Metric slipped: 1 bug, target 0 bugs")
        try Self.write(["issues": [["key": "ACME-1", "title": "Login loops", "state": "open", "updated": earlier],
                                   ["key": "ACME-3", "title": "Search is slow", "state": "open", "updated": ISO8601DateFormatter().string(from: Date())]],
                        "comments": []], to: issues)
        try await poll(automation, on: h)
        #expect(await inbox(automation, on: h) == ["tracker list_issues item ACME-3:"])
        let item = try #require(await server.enqueueValue { @Sendable in server.loopStore.inbox(id).first?.text })
        #expect(item.contains("Search is slow"))

        // Restarted over the same files: the tracker's cursor holds, so ACME-3 doesn't come again.
        h.stop(keepFiles: true)
        h = try ScratchServer(dir: h.dir, triggerSource: source)
        serve(h, log: log)
        try await poll(automation, on: h)
        #expect(await inbox(automation, on: h) == ["tracker list_issues item ACME-3:"])
        let status = await h.server.automationTriggers.status(of: automation)
        #expect(status.sources?.first?.seen == 1 && status.sources?.first?.problem == nil)
    }
}
