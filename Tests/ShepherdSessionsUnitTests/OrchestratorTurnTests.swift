import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

/// What an Orchestrator turn launches and reads (`OrchestratorTurn`), with no process.
@Suite("Orchestrator turn")
struct OrchestratorTurnTests {
    @Test func anUnreadableProcessIsNotAnEmptyWriterScan() {
        var scan = ThreadProcessSweep.Report()
        scan.incompleteInspection = true
        #expect(!scan.confirmedEmpty)
        scan.incompleteInspection = false
        scan.enumerated = false
        #expect(!scan.confirmedEmpty)
        scan.enumerated = true
        scan.unconfirmed = 1
        #expect(!scan.confirmedEmpty)
        scan.unconfirmed = 0
        #expect(scan.confirmedEmpty)
    }

    static let home = PiLaunchTests.home
    static let agent = AgentID(rawValue: "agent-1")
    static let extensionPath = "/Users/me/Library/Application Support/Shepherd/orchestrator's.ts"

    func launch(lead: Bool, cwd: String = PiLaunchTests.cwd, model: String? = nil) throws -> SessionCommand {
        try OrchestratorTurn.command(home: Self.home, agent: Self.agent, session: "sess-1", cwd: cwd, model: model, lead: lead,
                                     socket: "/tmp/s.sock", extensionPath: Self.extensionPath)
    }

    func script(_ command: SessionCommand) -> String { command.argv[3] }

    func choice(lead: Bool, thinking: String? = nil, tier: ServiceTier? = nil) throws -> SessionCommand {
        try OrchestratorTurn.command(home: Self.home, agent: Self.agent, session: "sess-1", cwd: PiLaunchTests.cwd, model: "anthropic/claude-sonnet-4-5",
                                     thinking: thinking, serviceTier: tier, lead: lead, socket: "/tmp/s.sock", extensionPath: Self.extensionPath)
    }

    @Test func aLeadStartsItsFreshSessionAtTheChosenLevel() throws {
        #expect(script(try choice(lead: true, thinking: "high")).contains(" --thinking 'high'"))
        #expect(!script(try choice(lead: true)).contains("--thinking"))
    }

    @Test func fastSpeedLoadsTheServiceTierExtensionForTheLeadAndNobodyElse() throws {
        let tier = ServiceTierExtension.path(in: Self.home)
        let fast = try choice(lead: true, tier: .fast)
        #expect(script(fast).hasSuffix(" -e '\(tier)'"))
        #expect(script(fast).components(separatedBy: " -e ").count == 3, "the Orchestrator's and the tier's, no other")
        #expect(fast.env[ServiceTierExtension.environmentKey] == ServiceTierFile.url(for: Self.agent, in: Self.home)?.path)
        for command in [try choice(lead: true), try choice(lead: true, tier: .standard), try choice(lead: false, tier: .fast)] {
            #expect(script(command).components(separatedBy: " -e ").count == 2)
            #expect(command.env[ServiceTierExtension.environmentKey] == nil)
        }
    }

    @Test func leadHasNoBuiltInToolsAndOnlyTheOrchestratorExtension() throws {
        let command = try launch(lead: true, model: "anthropic/claude-sonnet-4-5")
        let script = script(command)
        #expect(command.argv.prefix(3) == ["/bin/zsh", "-l", "-c"])
        #expect(script.contains(" --session-id 'sess-1'"))
        #expect(script.contains(" --no-builtin-tools --no-extensions --no-context-files"))
        #expect(script.contains(" --no-approve"))
        #expect(script.contains(" --no-mcp"))
        #expect(script.contains(" --model 'anthropic/claude-sonnet-4-5'"))
        #expect(script.hasSuffix(" -e '/Users/me/Library/Application Support/Shepherd/orchestrator'\"'\"'s.ts'"))
        #expect(script.components(separatedBy: " -e ").count == 2, "the one extension")
        #expect(command.env == ["SHEPHERD_AGENT_ID": "agent-1", "SHEPHERD_SOCKET": "/tmp/s.sock", "SHEPHERD_ORCHESTRATOR_ROLE": "lead"])
    }

    @Test func engineerKeepsCodingToolsAndOnlyTheOrchestratorExtension() throws {
        let command = try launch(lead: false)
        let script = script(command)
        #expect(!script.contains("--no-builtin-tools"))
        #expect(!script.contains("--no-context-files"))
        #expect(script.contains(" --approve"))
        #expect(script.contains(" --no-extensions --no-mcp -e "))
        #expect(!script.contains(" --model "))
        #expect(script.components(separatedBy: " -e ").count == 2)
        #expect(command.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "engineer")
        #expect(command.env["SHEPHERD_AGENT_ID"] == "agent-1")
    }

    @Test func anEngineerInTheHomeFolderTrustsNoProject() throws {
        #expect(script(try launch(lead: false, cwd: "/Users/me")).contains(" --no-approve"))
    }

    @Test func onlyAssistantTextIsVisibleAndBlockEndsReplaceDeltas() throws {
        func delta(_ json: String) throws -> RPCAssistantDelta {
            try JSONDecoder().decode(RPCAssistantDelta.self, from: Data(json.utf8))
        }
        var stream = OrchestratorAssistant()
        let text = try delta(#"{"type":"text_delta","contentIndex":1,"delta":"Checking"}"#)
        stream.start(.init(role: "user", content: [.text("Private wakeup")]))
        let leaked = stream.update(text)
        #expect(!leaked)
        #expect(stream.text.isEmpty)
        stream.start(.init(role: "assistant", content: []))
        let thinking = try delta(#"{"type":"thinking_delta","contentIndex":0,"delta":"Hidden"}"#)
        let tool = try delta(#"{"type":"toolcall_delta","contentIndex":1,"delta":"Private argument"}"#)
        let thought = stream.update(thinking)
        let argument = stream.update(tool)
        let displayed = stream.update(text)
        #expect(!thought && !argument && displayed)
        #expect(stream.text == "Checking")
        let end = try delta(#"{"type":"text_end","contentIndex":1,"content":"Checked."}"#)
        let replaced = stream.update(end)
        #expect(replaced)
        #expect(stream.text == "Checked.")
    }

    @Test func theAnswerIsTheLastAssistantText() {
        let first = RPCMessage(role: "assistant", content: [.text("draft")])
        let last = RPCMessage(role: "assistant", content: [.text("Done. "), .toolCall(id: "c", name: "t", arguments: nil), .text("Shipped.")])
        let user = RPCMessage(role: "user", content: [.text("hi")])
        #expect(OrchestratorTurn.answer(messages: [user, first, last, user], fallback: nil) == .success("Done. Shipped."))
    }

    @Test func withoutMessagesTheLastFinishedReplyAnswers() {
        let seen = RPCMessage(role: "assistant", content: [.text("seen")])
        #expect(OrchestratorTurn.answer(messages: [], fallback: seen) == .success("seen"))
        #expect(OrchestratorTurn.answer(messages: [], fallback: nil) == .success(""))
    }

    @Test func aProviderErrorOrAnAbortIsNotAnAnswer() {
        let failed = RPCMessage(role: "assistant", content: [.text("partial")], stopReason: "error", errorMessage: "529 overloaded")
        let bare = RPCMessage(role: "assistant", content: [], stopReason: "error")
        let aborted = RPCMessage(role: "assistant", content: [.text("partial")], stopReason: "aborted")
        #expect(OrchestratorTurn.answer(messages: [failed], fallback: nil) == .failure(.provider("529 overloaded")))
        #expect(OrchestratorTurn.answer(messages: [bare], fallback: nil) == .failure(.provider("The provider returned an error.")))
        #expect(OrchestratorTurn.answer(messages: [aborted], fallback: nil) == .failure(.stopped))
    }

    @Test(arguments: [("select", true), ("confirm", true), ("input", true), ("editor", true),
                      ("notify", false), ("setStatus", false), ("setWidget", false), ("setTitle", false), ("set_editor_text", false)])
    func onlyDialogsWaitForAPerson(method: String, dialog: Bool) throws {
        let request = try JSONDecoder().decode(RPCExtensionUIRequest.self, from: Data(#"{"id":"u","method":"\#(method)"}"#.utf8))
        #expect(OrchestratorTurn.isDialog(request) == dialog)
    }
}
