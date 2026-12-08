import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// A Goal loop's MCP sources and MCP metric on the trigger clock, against a stand-in MCP caller: a
/// source's first poll learns what is there, each later item it hasn't seen lands in the inbox once,
/// a batch starts one cycle only when the loop starts on signals, the cursor outlives a restart, and
/// failures pause the loop. Nothing here is a particular service: a chat-like source and an
/// issue-tracker-like metric go through the same code.
@Suite("Loop MCP sources on the trigger clock")
struct LoopMCPSourceTests {
    typealias World = AutomationTriggersTests.World

    static func result(_ json: Any) -> Data {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), as: UTF8.self)
        return try! JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": text]]])
    }

    static func messages(_ list: [(ts: String, text: String)]) -> Result<Data, LoopMCP.Failure> {
        .success(result(["messages": list.map { ["ts": $0.ts, "user": "ana", "text": $0.text] }]))
    }

    static let search = LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages", arguments: #"{"channel":"bugs","since":"{{since}}"}"#),
                                      items: "messages", id: "ts", intervalSeconds: 300)

    static func chatLoop(onSignal: Bool) -> Automation {
        var automation = Automation(id: AutomationID(rawValue: "chat-bugs"), name: "Chat bugs", prompt: "Fix reported bugs.", cwd: "/tmp")
        automation.loop = LoopSpec(goal: "Bugs reported in #bugs get a fix", signals: [.mcp(search)], mcpServers: ["team-chat"], onSignal: onSignal)
        return automation
    }

    static func titles(_ world: World) -> [String] { world.with { $0.started.flatMap { $0.map(\.title) } } }

    @Test func newItemsLandInTheInboxOnceAndABatchStartsOneCycle() async throws {
        let world = World()
        world.automations = [Self.chatLoop(onSignal: true)]
        world.mcp["search_messages"] = Self.messages([("1001.1", "deploy done")])
        let engine = await AutomationTriggersTests.engine(world)
        let start = world.with { $0.now }
        await engine.tick()
        // The first poll only learns what is already there.
        #expect(world.with { $0.inbox.isEmpty } && Self.titles(world).isEmpty)
        let first = try #require(world.with { $0.mcpCalls.first })
        #expect(first.server == "team-chat" && first.tool == "search_messages")
        let firstArguments = try #require(JSONSerialization.jsonObject(with: first.arguments) as? [String: String])
        #expect(firstArguments["channel"] == "bugs")
        #expect(firstArguments["since"] == ISO8601DateFormatter().string(from: start.addingTimeInterval(-LoopMCPSource.overlap)))

        // Not due yet: nothing is called.
        world.advance(120)
        await engine.tick()
        #expect(world.with { $0.mcpCalls.count } == 1)

        world.mcp["search_messages"] = Self.messages([("1001.1", "deploy done"), ("1002.1", "Checkout crashes on Safari"), ("1003.1", "lunch?")])
        world.advance(240)
        await engine.tick()
        #expect(world.with { $0.inbox.map(\.name) } == ["team-chat 1002.1", "team-chat 1003.1"])
        let text = world.with { $0.inbox.first?.text ?? "" }
        #expect(text.hasPrefix("team-chat search_messages item 1002.1:\n") && text.contains("Checkout crashes on Safari"))
        #expect(Self.titles(world) == ["2 new from team-chat search_messages"], "one cycle triages the batch")
        // {{since}} reaches back from the previous poll.
        let second = try #require(JSONSerialization.jsonObject(with: world.with { $0.mcpCalls.last!.arguments }) as? [String: String])
        #expect(second["since"] == ISO8601DateFormatter().string(from: start.addingTimeInterval(-LoopMCPSource.overlap)))

        // Seen items never come back; a new one does.
        world.mcp["search_messages"] = Self.messages([("1002.1", "Checkout crashes on Safari"), ("1004.1", "Login button does nothing")])
        world.with { $0.live = [:] }
        world.advance(300)
        await engine.tick()
        #expect(world.with { $0.inbox.map(\.name) } == ["team-chat 1002.1", "team-chat 1003.1", "team-chat 1004.1"])

        let status = await engine.status(of: Self.chatLoop(onSignal: true))
        #expect(status.sources == [LoopSourceStatus(server: "team-chat", tool: "search_messages", lastPolledAt: world.with { $0.now.timeIntervalSince1970 },
                                                    nextPollAt: world.with { $0.now.timeIntervalSince1970 } + 300, seen: 4)])
    }

    @Test func withoutTheSignalTriggerNewItemsWaitForTheNextCycle() async {
        let world = World()
        world.automations = [Self.chatLoop(onSignal: false)]
        world.mcp["search_messages"] = Self.messages([])
        let engine = await AutomationTriggersTests.engine(world)
        await engine.tick()
        world.mcp["search_messages"] = Self.messages([("1002.1", "Checkout crashes on Safari")])
        world.advance(300)
        await engine.tick()
        #expect(world.with { $0.inbox.map(\.name) } == ["team-chat 1002.1"])
        #expect(Self.titles(world).isEmpty)
    }

    @Test func theCursorOutlivesARestart() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let world = World()
        world.automations = [Self.chatLoop(onSignal: true)]
        world.mcp["search_messages"] = Self.messages([("1001.1", "deploy done")])
        await AutomationTriggersTests.engine(world, url: url).tick()
        world.mcp["search_messages"] = Self.messages([("1001.1", "deploy done"), ("1002.1", "Checkout crashes on Safari")])
        world.advance(300)
        await AutomationTriggersTests.engine(world, url: url).tick()
        #expect(world.with { $0.inbox.map(\.name) } == ["team-chat 1002.1"])

        // A host started again reads the ids it saw: nothing is signalled twice, and it polls on its interval.
        world.with { $0.live = [:] }
        let restarted = await AutomationTriggersTests.engine(world, url: url)
        world.advance(300)
        await restarted.tick()
        #expect(world.with { $0.inbox.count } == 1)
        #expect(Self.titles(world).count == 1)
        #expect(world.with { $0.mcpCalls.count } == 3)
    }

    @Test func failedPollsPauseTheLoopAndASignInNeededPausesItAtOnce() async throws {
        let world = World()
        let automation = Self.chatLoop(onSignal: true)
        world.automations = [automation]
        world.mcp["search_messages"] = .failure(LoopMCP.Failure("team-chat didn't answer within 120 seconds."))
        let engine = await AutomationTriggersTests.engine(world)
        await engine.tick()
        world.advance(300)
        await engine.tick()
        #expect(await engine.status(of: automation).state == .active)
        #expect(await engine.status(of: automation).sources?.first?.failures == 2)
        world.advance(300)
        await engine.tick()
        let status = await engine.status(of: automation)
        #expect(status.state == .paused)
        #expect(status.reason == "Its team-chat source failed: team-chat didn't answer within 120 seconds. Fix it, then resume.")
        #expect(AutomationTriggersTests.loopNotes(world) == ["guardrail: Chat bugs paused"])

        try await engine.resume(automation.id)
        world.mcp["search_messages"] = .failure(LoopMCP.Failure("team-chat needs a sign-in: Settings ▸ MCP servers ▸ team-chat ▸ Sign in.", permanent: true))
        world.advance(60)
        await engine.tick()
        #expect(await engine.status(of: automation).state == .paused, "a sign-in won't come back by itself")
    }

    @Test func aSignalQueuesACycleOnlyForALoopThatStartsOnSignals() async throws {
        let world = World()
        let starts = Self.chatLoop(onSignal: true), waits = Self.chatLoop(onSignal: false)
        world.automations = [starts]
        world.mcp["search_messages"] = Self.messages([])
        let engine = await AutomationTriggersTests.engine(world)
        #expect(try await engine.signal(starts, title: "Signal: crash report") == true)
        #expect(try await engine.signal(waits, title: "Signal: crash report") == false)
        await engine.tick()
        #expect(Self.titles(world) == ["Signal: crash report"])
        try await engine.pause(starts.id)
        #expect(try await engine.signal(starts, title: "Signal: another") == false, "a paused loop starts nothing")
    }

    // MARK: An MCP metric

    static func trackerLoop(path: String?) -> Automation {
        var automation = Automation(id: AutomationID(rawValue: "bug-backlog"), name: "Bug backlog", prompt: "Close bugs.", cwd: "/tmp")
        automation.loop = LoopSpec(goal: "Fewer than 10 open bugs",
                                   metric: LoopMetricSpec(source: .mcp(LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#), path: path),
                                                          unit: "bugs", target: 10),
                                   mcpServers: ["tracker"])
        return automation
    }

    @Test func anMCPMetricReadsAPathOrTheLastNumberAndSlipsLikeAnyReading() async throws {
        let world = World()
        world.automations = [Self.trackerLoop(path: "data.total")]
        world.mcp["count_issues"] = .success(Self.result(["data": ["total": 14, "updated": "2026-12-07"]]))
        let engine = await AutomationTriggersTests.engine(world)
        await engine.tick()
        #expect(world.with { $0.readings.map(\.value) } == [14])
        #expect(AutomationTriggersTests.titles(world) == ["Metric slipped: 14 bugs, target 10 bugs"], "the metric trigger fires as for any reading")
        let call = try #require(world.with { $0.mcpCalls.first })
        #expect(try JSONSerialization.jsonObject(with: call.arguments) as? [String: String] == ["state": "open"])

        let plain = World()
        plain.automations = [Self.trackerLoop(path: nil)]
        plain.mcp["count_issues"] = .success(try JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": "There are 9 open issues."]]]))
        let other = await AutomationTriggersTests.engine(plain)
        await other.tick()
        #expect(plain.with { $0.readings.map(\.value) } == [9])

        let broken = World()
        broken.automations = [Self.trackerLoop(path: "data.total")]
        broken.mcp["count_issues"] = .success(Self.result(["data": ["count": 3]]))
        await AutomationTriggersTests.engine(broken).tick()
        #expect(broken.with { $0.readings.first?.failure } == "The tool's result has nothing at data.total.")
    }
}
