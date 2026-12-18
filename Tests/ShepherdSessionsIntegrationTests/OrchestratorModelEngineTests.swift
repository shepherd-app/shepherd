import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Real catalog, launcher, sandbox and resumed pi session. Only the loopback fixture receives prompts.
@Suite("Orchestrator worker model pins through bundled pi", .integrationTimeLimit,
       .enabled(if: EngineSmoke.engine != nil, "set SHEPHERD_ENGINE_SMOKE to the staged engine"))
struct OrchestratorModelEngineTests {
    @Test func realDiscoveryAndResumedWorkerUseExactModelAndThinking() async throws {
        let engine = try #require(EngineSmoke.engine)
        let f = try OrchestratorOwnerTests.Fixture()
        let env = ["HOME": f.root.path, "ZDOTDIR": f.root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let provider = try RPCProcess(executable: engine.node.path,
                                      arguments: [EngineSmoke.repository.appendingPathComponent("Tests/Extensions/engine-provider.mjs").path],
                                      directory: f.root, environment: env)
        defer { provider.stop() }
        try await eventually("the loopback provider listens") { !provider.records.isEmpty || !provider.isRunning }
        let port = try #require(provider.records.first?["port"] as? Int)
        let pi = PiSetup(engine: .bundled(engine), home: f.root.appendingPathComponent("support/pi"), userHome: f.root.path)
        let home = pi.files
        try home.install()
        try Data(#"{"anthropic":{"type":"api_key","key":"fixture-only"},"openai-codex":{"type":"oauth","access":"fixture","refresh":"fixture","expires":4000000000000,"accountId":"synthetic"}}"#.utf8)
            .write(to: home.directory.appendingPathComponent("auth.json"))
        let models = """
        {"providers":{
          "oak":{"baseUrl":"http://127.0.0.1:\(port)/v1","api":"openai-completions","apiKey":"fixture-only","models":[{"id":"first","reasoning":true}]},
          "pine":{"baseUrl":"http://127.0.0.1:\(port)/v1","api":"openai-completions","apiKey":"fixture-only","models":[{"id":"team/next","reasoning":true}]}
        }}
        """
        try Data(models.utf8).write(to: home.directory.appendingPathComponent("models.json"))
        var settings = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? [String: Any])
        settings["defaultProvider"] = "oak"
        settings["defaultModel"] = "first"
        try JSONSerialization.data(withJSONObject: settings).write(to: home.settings)
        let catalog = PiModelCatalog(home: home, timeout: 20, environment: env, ready: { true })
        let listing = catalog.listing()
        let available = catalog.entries().map(\.id)
        try #require(available.contains(where: { $0.hasPrefix("anthropic/") }))
        try #require(available.contains(where: { $0.hasPrefix("openai-codex/") }))
        try #require(available.contains("oak/first") && available.contains("pine/team/next"))
        f.owner.setModels(listing)
        let guide = try f.owner.tool(.team, agent: f.lead, spaces: [f.space])
        #expect(available.allSatisfy { guide.contains($0) })
        #expect(guide.contains("Unpinned engineers use: oak/first\n"))

        let queue = DispatchQueue(label: "test.orchestrator.models")
        let runner = OrchestratorRunner(queue: queue, setup: pi, socket: f.root.appendingPathComponent("unused.sock").path,
                                        extensionPath: { EngineSmoke.repository.appendingPathComponent("Extensions/shepherd-orchestrator.ts").path })
        runner.extraEnvironment = env
        func run(_ launch: OrchestratorOwner.Launch, level: String? = nil) async throws -> String {
            let turn = launch.turn
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try runner.start(agent: turn.agent, session: turn.session, cwd: turn.folder, model: turn.model,
                                         thinking: level ?? turn.thinking, reassert: launch.reassert, lead: false, prompt: launch.prompt) {
                            continuation.resume(with: $0)
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Rae", expertise: "Review", initiative: nil,
                                     spaceID: f.space.id, title: "Review", prompt: "Check", model: "oak/first", thinking: "low"),
                             agent: f.lead, spaces: [f.space])
        let first = try #require(f.workers.first)
        let answer = try await run(first)
        #expect(answer == "ok")
        f.owner.finish(first.turn.agent, result: .success(answer))
        let work = try #require(first.turn.assignment)
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work, prompt: "Check again", model: "pine/team/next", thinking: "high"),
                             agent: f.lead, spaces: [f.space])
        let next = try #require(f.workers.last)
        #expect(next.turn.session == first.turn.session)
        #expect(try await run(next) == "ok")
        // A stale catalog could promise a level pi actually clamps. Success from the setter is not enough.
        do {
            _ = try await run(next, level: "max")
            Issue.record("A silently downgraded worker received a prompt")
        } catch OrchestratorTurnFailure.rejected(let reason) {
            #expect(reason.contains("did not confirm reasoning level max"))
        }
        let directory = home.orchestratorSession(next.turn.session)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
        try #require(files.count == 1)
        let replies = try Data(contentsOf: files[0]).split(separator: UInt8(ascii: "\n")).compactMap { line -> String? in
            let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            guard let message = row?["message"] as? [String: Any], message["role"] as? String == "assistant" else { return nil }
            return ["provider", "model", "thinkingLevel"].compactMap { message[$0] as? String }.joined(separator: "/")
        }
        #expect(replies == ["oak/first/low", "pine/team/next/high"])
    }
}
