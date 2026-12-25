import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// A Kestrel thread's Shepherd tools as the host serves them over the thread's RPC channel (`ShepherdHostTools`): what is
/// registered, what a call is answered with, and how a call the host stops ends. What the tools ask the host is the
/// integration tests' (`KestrelThreadTests`).
@Suite("Shepherd's tools on Kestrel's channel")
struct ShepherdHostToolsTests {
    /// What the bridge sends Kestrel, delivered to whoever waits for it.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<RPCCommand, Never>?
        private var commands: [RPCCommand] = []
        func add(_ command: RPCCommand) {
            let waiter: CheckedContinuation<RPCCommand, Never>? = lock.withLock {
                guard let waiting else { commands.append(command); return nil }
                self.waiting = nil
                return waiting
            }
            waiter?.resume(returning: command)
        }
        func next() async -> RPCCommand {
            await withCheckedContinuation { continuation in
                let ready: RPCCommand? = lock.withLock {
                    guard !commands.isEmpty else { waiting = continuation; return nil }
                    return commands.removeFirst()
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }

    private static func bridge(_ sent: Sent) -> ShepherdHostTools {
        ShepherdHostTools(agentID: "agent-1", connect: { throw ToolFailure("no host here") }, send: { sent.add($0) })
    }

    private static let picture = ShepherdTool.blocks(name: "picture", description: "A picture.",
                                                     parameters: #"{"type":"object","properties":{"scale":{"type":"number"}}}"#) { arguments, _ in
        [.text("scale \(arguments["scale"] as? Int ?? -1)"), .image(data: "AAAA", mimeType: "image/png")]
    }

    @Test func onlyAuditedDeferredQueriesCanOverlap() throws {
        let features = KestrelFeatures(agentID: .init(), sessionID: "s", cwd: "/work", environment: ["SHEPHERD_DEFER_TOOLS": "1"],
                                       userHome: "/home", stateDirectory: URL(fileURLWithPath: "/state"), queue: .main)
        let names = ["app_list", "app_stop", "loop_read", "browser_read", "project_read_file", "project_read_unknown"]
        let tools = features.offered(names.map { RPCHostTool(name: $0, description: "", parameters: .object([:])) })
        let encoded = try JSONEncoder().encode(tools)
        let rows = try #require(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        #expect(rows.compactMap { $0["parallelRead"] as? Bool == true ? $0["name"] as? String : nil }
                == ["app_list", "loop_read", "project_read_file", "describe_tool"])
        #expect(rows.allSatisfy { $0["codemode"] as? Bool == true })
    }

    @Test func registrationOffersEachToolWithItsSchema() {
        let broken = ShepherdTool(name: "broken", description: "Bad schema.", parameters: "not json") { _, _ in "" }
        let registration = Self.bridge(Sent()).registration(environment: [:], tools: [Self.picture, broken])
        guard case .registerTools(let tools) = registration else { Issue.record("not a registration"); return }
        #expect(tools.map(\.name) == ["picture", "broken"])
        #expect(tools[0].parameters == .object(["type": .string("object"), "properties": .object(["scale": .object(["type": .string("number")])])]))
        #expect(tools[1].parameters == .object(["type": .string("object"), "properties": .object([:])]), "a schema that doesn't read offers no arguments")
    }

    @Test func aCallIsAnsweredInBlocksWithItsArgumentsAsJSONReadsThem() async {
        let sent = Sent()
        let tools = Self.bridge(sent)
        _ = tools.registration(environment: [:], tools: [Self.picture])
        tools.call(id: "hosttool_1", name: "picture", arguments: .object(["scale": .number(2)]))
        #expect(await sent.next() == .toolResponse(id: "hosttool_1", content: [.text("scale 2"), .image(data: "AAAA", mimeType: "image/png")], isError: false))
        tools.call(id: "hosttool_2", name: "missing", arguments: nil)
        #expect(await sent.next() == .toolResponse(id: "hosttool_2", content: [.text("Unknown tool: missing")], isError: true))
    }

    @Test func aStoppedCallStopsWaitingAndIsNotAnswered() async {
        let sent = Sent()
        let tools = Self.bridge(sent)
        let waiting = Sent()
        let slow = ShepherdTool(name: "slow", description: "Waits until stopped.", parameters: "{}") { _, _ in
            let stopped = DispatchSemaphore(value: 0)
            let call = ToolCallCancellation.current
            _ = call?.onCancel { stopped.signal() }
            waiting.add(.abort)
            stopped.wait()
            try call?.check()
            return "finished"
        }
        _ = tools.registration(environment: [:], tools: [slow, Self.picture])
        tools.call(id: "hosttool_1", name: "slow", arguments: nil)
        _ = await waiting.next()
        tools.cancel(id: "hosttool_1")
        // The next answer Kestrel gets is the next call's: the stopped one says nothing.
        tools.call(id: "hosttool_2", name: "picture", arguments: nil)
        guard case .toolResponse(let id, _, _) = await sent.next() else { Issue.record("not an answer"); return }
        #expect(id == "hosttool_2")
    }

    @Test func aCancellationRunsWhatWatchesItOnceAndAtOnceWhenLate() {
        let call = ToolCallCancellation()
        var heard = 0
        let watch = call.onCancel { heard += 1 }
        let removed = call.onCancel { heard += 100 }
        call.remove(removed)
        #expect(throws: Never.self) { try call.check() }
        call.cancel()
        call.cancel()
        #expect(heard == 1)
        _ = call.onCancel { heard += 10 }
        #expect(heard == 11, "a watch after the stop hears it at once")
        #expect(throws: ToolFailure.self) { try call.check() }
        _ = watch
        #expect(call.run { ToolCallCancellation.current } === call)
        #expect(ToolCallCancellation.current == nil)
    }

    /// A host started from another agent's shell carries that agent's settings: none of them is the thread's.
    @Test func theToolsReadOnlyTheLaunchsEnvironmentAndWhatAProcessNeedsToRun() {
        let environment = ShepherdHostTools.environment(launch: ["SHEPHERD_PANES": "1", "PATH": "/launch"],
                                                        host: ["PATH": "/host", "HOME": "/Users/fixture", "SHEPHERD_DESIGN_ID": "d1",
                                                               "SHEPHERD_COMPUTER_USE": "/elsewhere/driver", "SHEPHERD_DEFER_TOOLS": "1",
                                                               "NODE_OPTIONS": "--require /elsewhere.js", "CUA_DRIVER_RS_HOME": "/elsewhere"])
        #expect(environment == ["SHEPHERD_PANES": "1", "PATH": "/launch", "HOME": "/Users/fixture"])
    }

    /// The tools run in the host's process, so the thread's folder is told to them.
    @Test func theToolsAreToldTheThreadsFolder() {
        let environment = ShepherdHostTools.environment(launch: [:], folder: "/thread", host: [ShepherdTools.folderKey: "/another"])
        #expect(ShepherdTools.Context(environment: environment).folder == "/thread")
    }

    /// agent_read of a harness's thread reads as the panes extension reads pi's branch: text only, the latest page or the
    /// next after a cursor, each entry and the whole page bounded.
    @Test func aHostedReadPagesTheThreadsTextAsThePanesExtensionDoes() throws {
        func row(_ id: String, _ role: String, _ text: String, thinking: Bool = false) -> NativeThreadMessage {
            NativeThreadMessage(entryID: id, role: role, blocks: (thinking ? [NativeThreadBlock(kind: .thinking, text: "hidden")] : [])
                                + [NativeThreadBlock(kind: .text, text: text)])
        }
        let history = [row("e1", "user", "hello"), row("e2", "assistant", "ok", thinking: true), row("e3", "user", String(repeating: "x", count: 4100)),
                       NativeThreadMessage(entryID: "e4", role: "compactionSummary", blocks: [], compaction: NativeCompaction(phase: .done, summary: "summed")),
                       row("e5", "assistant", "done")]
        func page(_ after: String?, _ limit: Int?) throws -> [String: Any] {
            let text = try #require(SessionServer.hostedRead(history, after: after, limit: limit))
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        let latest = try page(nil, 2)
        #expect((latest["messages"] as? [[String: Any]])?.map { $0["id"] as? String } == ["e4", "e5"])
        #expect((latest["messages"] as? [[String: Any]])?.first?["role"] as? String == "compaction")
        #expect((latest["messages"] as? [[String: Any]])?.first?["text"] as? String == "summed")
        #expect(latest["omittedEarlier"] as? Bool == true && latest["nextCursor"] as? String == "e5")

        let next = try page("e1", 2)
        let rows = try #require(next["messages"] as? [[String: Any]])
        #expect(rows.map { $0["text"] as? String } == ["ok", String(repeating: "x", count: 4000)], "text only, each cut at 4000")
        #expect(rows.last?["truncated"] as? Bool == true && next["hasMore"] as? Bool == true && next["nextCursor"] as? String == "e3")
        #expect(SessionServer.hostedRead(history, after: "elsewhere", limit: nil) == nil, "a cursor from another branch is an error")
    }
}
