import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Auto Rename, asked by the app over `host.sock` as a phone or another Mac asks (`RemoteAgentAction.autoRename`): the host reads the
/// thread's saved conversation, has the Short text model name it, and keeps the name. No thread here is running.
@Suite("Auto Rename", .integrationTimeLimit)
struct AutoRenameTests {
    /// A host whose pi answers a one-reply call with `answer`, saying what it was asked and on which model.
    private struct Rig {
        let host: ScratchServer
        let client: RemoteHostClient
        let space: Space

        var asked: String { (try? String(contentsOf: host.dir.appendingPathComponent("asked"), encoding: .utf8)) ?? "" }
        var launches: String { (try? String(contentsOf: host.dir.appendingPathComponent("launches"), encoding: .utf8)) ?? "" }
        var gate: URL { host.dir.appendingPathComponent("gate") }

        static func start(answer: String, shortText: String, held: Bool = false) async throws -> Rig {
            let dir = try makeScratchDirectory("auto-rename")
            let stub = dir.appendingPathComponent("pi-engine")
            try """
                #!/bin/sh
                echo "$@" >> '\(dir.path)/launches'
                cat > '\(dir.path)/asked'
                touch '\(dir.path)/started'
                while [ -e '\(dir.path)/gate' ]; do sleep 0.02; done
                printf '%s\\n' '\(answer)'

                """.write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            if held { try Data().write(to: dir.appendingPathComponent("gate")) }
            let pi = PiSetup(engine: PiEngine(command: [stub.path], packageDirectory: nil, version: nil, node: .onPath("node")),
                             home: dir.appendingPathComponent("pi"), userHome: dir.path)
            let host = try ScratchServer(dir: dir, pi: pi)
            await MainActor.run {
                host.server.serveThreads(ThreadHosting(defaults: {
                    ThreadHosting.Defaults(model: "stub/default", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                           worktreeFetchBeforeCreate: false)
                }, launch: {
                    var settings = AgentLaunchSettings()
                    settings.textGenerationModel = shortText
                    return settings
                }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
            }
            let socket = dir.appendingPathComponent("h.sock").path, tokenURL = dir.appendingPathComponent("remote-token")
            try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
            let client = RemoteHostClient(localSocket: socket)
            _ = try await client.connect(host: "", port: 0, token: try String(contentsOf: tokenURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), clientName: "Shepherd")
            return Rig(host: host, client: client, space: Fixture.space(path: dir.path))
        }

        func stop() {
            client.disconnect()
            host.stop()
        }

        /// A stopped pi thread with `said` in its session file.
        func thread(_ name: String, model: String? = nil, said: [(role: String, text: String)]) async throws -> AgentID {
            var made = Fixture.agent(in: space, name: name, nameIsFinal: true)
            made.agent.model = model
            try await host.seed(Fixture.workspace([made, Fixture.agent(in: space, name: "Fix cart shipping")], space: space))
            guard !said.isEmpty else { return made.agent.id }
            let folder = host.server.pi.files.sessionDirectory(forCwd: space.path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.lines(said).write(to: folder.appendingPathComponent("2026_\(made.agent.effectivePiSessionID).jsonl"))
            return made.agent.id
        }

        static func lines(_ said: [(role: String, text: String)]) throws -> Data {
            var data = Data(#"{"type":"session"}"#.utf8) + Data("\n".utf8)
            for (index, message) in said.enumerated() {
                var entry: [String: Any] = ["type": "message", "id": "m\(index)",
                                            "message": ["role": message.role, "content": [["type": "text", "text": message.text]]]]
                if index > 0 { entry["parentId"] = "m\(index - 1)" }
                data += try JSONSerialization.data(withJSONObject: entry) + Data("\n".utf8)
            }
            return data
        }

        func agent(_ id: AgentID) -> Agent? { host.server.state.agents.first { $0.id == id } }
        func rename(_ id: AgentID) async throws { try await client.agentAction(agentID: id, action: .autoRename) }
        func refusal(_ id: AgentID) async -> String? {
            do { try await rename(id); return nil }
            catch RemoteHostClientError.rejected(_, let message) { return message }
            catch { return String(describing: error) }
        }
    }

    private static let said = [(role: "user", text: "Fix the cart total"), (role: "assistant", text: "Fixed the rounding."),
                               (role: "user", text: "Now add coupons to checkout"), (role: "assistant", text: "Coupons apply at checkout.")]

    @Test func theShortTextModelNamesAThreadFromItsConversation() async throws {
        let rig = try await Rig.start(answer: "\"Add checkout coupons.\"", shortText: "pi:acme/mini")
        defer { rig.stop() }
        let id = try await rig.thread("old name", model: "acme/large", said: Self.said)
        #expect(rig.client.capabilities.contains(RemoteProtocol.agentAutoRenameCapability))

        try await rig.rename(id)

        #expect(rig.agent(id)?.name == "Add checkout coupons", "a name typed earlier is replaced: the person asked")
        #expect(rig.agent(id)?.nameIsFinal == true, "the automatic namer leaves it alone")
        #expect(try rig.host.persisted().agents.first { $0.id == id }?.name == "Add checkout coupons")
        #expect(rig.launches.contains("--model acme/mini") && !rig.launches.contains("acme/large"), "Settings' model, not the thread's")
        for text in ["Fix the cart total", "Now add coupons to checkout", "Coupons apply at checkout.", "Fix cart shipping"] {
            #expect(rig.asked.contains(text))
        }
        #expect(!rig.asked.contains("old name"))
    }

    /// Automatic sends the conversation only to the model the thread already talks to.
    @Test func automaticUsesTheThreadsOwnModel() async throws {
        let rig = try await Rig.start(answer: "Fix cart total", shortText: "")
        defer { rig.stop() }
        let id = try await rig.thread("old name", model: "acme/large", said: Self.said)
        try await rig.rename(id)
        #expect(rig.agent(id)?.name == "Fix cart total")
        #expect(rig.launches.contains("--model acme/large"))
    }

    /// A stopped Claude Code thread, whose conversation is in its own files: the chosen model names it.
    @Test func aThreadOnAnotherHarnessIsNamedFromItsOwnTranscript() async throws {
        let rig = try await Rig.start(answer: "Pick launch date", shortText: "pi:acme/mini")
        defer { rig.stop() }
        let claude = ClaudeHarness(support: rig.host.dir)
        rig.host.server.harnesses[.claude] = claude
        var made = Fixture.agent(in: rig.space, name: "old name")
        made.agent.engine = .claude
        try await rig.host.seed(Fixture.workspace([made], space: rig.space))
        let folder = rig.host.dir.appendingPathComponent("ClaudeCode/threads/\(made.agent.effectivePiSessionID)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"role":"user","content":[{"type":"text","text":"Which launch date?"}]}"#.utf8).write(to: folder.appendingPathComponent("messages.jsonl"))
        try await rig.rename(made.agent.id)
        #expect(rig.agent(made.agent.id)?.name == "Pick launch date" && rig.asked.contains("Which launch date?"))
    }

    @Test func aFailureSaysWhyAndKeepsTheName() async throws {
        let rig = try await Rig.start(answer: "", shortText: "pi:acme/mini")
        defer { rig.stop() }
        let empty = try await rig.thread("Untouched", said: [])
        #expect(await rig.refusal(empty) == "“Untouched” has no messages to name it from yet.")
        #expect(rig.launches.isEmpty, "no model is asked about nothing")

        let id = try await rig.thread("Untouched", said: Self.said)
        #expect(await rig.refusal(id)?.contains("Check Short text in Settings ▸ Models") == true)
        #expect(rig.agent(id)?.name == "Untouched")
    }

    @Test func aNameTypedWhileTheModelAnswersStays() async throws {
        let rig = try await Rig.start(answer: "Add checkout coupons", shortText: "pi:acme/mini", held: true)
        defer { rig.stop() }
        let id = try await rig.thread("old name", said: Self.said)
        async let renamed: Void = rig.rename(id)
        try await eventually("the model to be asked") { FileManager.default.fileExists(atPath: rig.host.dir.appendingPathComponent("started").path) }
        try await rig.client.agentAction(agentID: id, action: .rename(name: "My name"))
        try FileManager.default.removeItem(at: rig.gate)
        try await renamed
        #expect(rig.agent(id)?.name == "My name")
    }
}
