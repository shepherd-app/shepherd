import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Orchestrator provider isolation", .integrationTimeLimit,
       .enabled(if: EngineSmoke.engine != nil, "requires staged engine"))
struct OrchestratorAuthTests {
    @Test func concurrentPrivateTurnsShareOneRefreshAndOnlyTheProvider() async throws {
        let root = try makeScratchDirectory("private-provider")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("pi")
        let cwd = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let setup = PiSetup(engine: .bundled(try #require(EngineSmoke.engine)), home: home, userHome: root.path)
        try #require(setup.prepare() == nil)
        let auth = home.appendingPathComponent("auth.json")
        let provider = home.appendingPathComponent("fixture-provider.ts")
        let source = #"""
        import fs from "node:fs";
        import path from "node:path";
        import { createAssistantMessageEventStream } from "@earendil-works/pi-ai";
        export default pi => {
          const home = process.env.PI_CODING_AGENT_DIR;
          const model = { id: "quill", provider: "private-test", name: "Quill", api: "openai-completions",
            baseUrl: "http://127.0.0.1:1/unused", reasoning: false, input: ["text"], contextWindow: 64000,
            maxTokens: 4096, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
          // This session hook must never get into either role's runtime.
          let leaked = false;
          pi.on("session_start", () => { leaked = true; });
          const stream = (chosen, context, options) => {
            const events = createAssistantMessageEventStream();
            let ok = chosen.id === model.id && !leaked && options.apiKey === "fixture-current";
            if (process.env.UNRELATED_API_KEY) ok = false;
            for (const name of ["auth.json", "models.json", "mcp-auth.json", ".shepherd-models/fixture/models.json"]) {
              for (const flag of ["r", "r+"]) {
                try { fs.closeSync(fs.openSync(path.join(home, name), flag)); ok = false; }
                catch (error) { if (error.code !== "EPERM") ok = false; }
              }
            }
            const message = { role: "assistant", content: [{ type: "text", text: ok ? "authorized" : "wrong scope" }],
              api: model.api, provider: model.provider, model: model.id, timestamp: Date.now(), stopReason: "stop",
              usage: { ...model.cost, totalTokens: 0, cost: { ...model.cost, total: 0 } } };
            events.push({ type: "done", reason: "stop", message }); events.end(); return events;
          };
          pi.registerProvider({ id: model.provider, name: model.name, getModels: () => [model],
            stream, streamSimple: stream, auth: { oauth: {
              name: "Synthetic", async login() { throw Error(); },
              async refresh(credential) {
                // A mock single-use endpoint: a replay or a sandboxed refresh fails.
                fs.writeFileSync(path.join(home, "rotated"), "once", { flag: "wx" });
                if (credential.refresh !== "fixture-old") throw Error();
                return { type: "oauth", refresh: "fixture-new", access: "fixture-current", expires: Date.now() + 3600000 };
              },
              async toAuth(credential) { return { apiKey: credential.access }; },
            } } });
        };
        """#
        try Data(source.utf8).write(to: provider)
        let settings = home.appendingPathComponent("settings.json")
        var config = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        config["extensions"] = (config["extensions"] as? [String] ?? []) + [provider.path]
        try JSONSerialization.data(withJSONObject: config).write(to: settings)
        try Data(#"{"private-test":{"type":"oauth","access":"fixture-expired","refresh":"fixture-old","expires":1}}"#.utf8).write(to: auth)
        try #require(setup.catalog.modelIDs().contains("private-test/quill"))
        let queue = DispatchQueue(label: "private-auth")
        let runner = OrchestratorRunner(queue: queue, setup: setup, socket: root.appendingPathComponent("s.sock").path)
        runner.extraEnvironment = ["UNRELATED_API_KEY": "must-not-inherit"]
        try Data(#"{"providers":{"other":{"baseUrl":"https://other.invalid","api":"openai-completions","apiKey":"unrelated","models":[{"id":"other"}]}}}"#.utf8)
            .write(to: home.appendingPathComponent("models.json"))
        try Data("{}".utf8).write(to: home.appendingPathComponent("mcp-auth.json"))
        let snapshots = home.appendingPathComponent(".shepherd-models/fixture")
        try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshots.appendingPathComponent("models.json"))
        @Sendable func turn(lead: Bool, reader: Bool = false) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try runner.start(agent: .init(), session: UUID().uuidString, cwd: cwd.path,
                                         model: "private-test/quill", lead: lead, readOnly: reader, prompt: "test") {
                            continuation.resume(with: $0)
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        async let engineer = turn(lead: false, reader: true)
        async let lead = turn(lead: true)
        let answers = try await [engineer, lead]
        #expect(answers == ["authorized", "authorized"])
        let persisted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as? [String: [String: Any]])
        #expect(persisted["private-test"]?["refresh"] as? String == "fixture-new")
        #expect(try await turn(lead: false) == "authorized")

        try Data("export default () => { throw Error('private-fixture-detail') }".utf8).write(to: provider)
        do {
            _ = try await turn(lead: false)
            Issue.record("An unavailable provider was used")
        } catch let failure as OrchestratorTurnFailure {
            #expect(failure.description.contains("private-test/quill"))
            #expect(failure.description.contains("signed in"))
            #expect(!failure.description.contains("private-fixture-detail"))
            #expect(!failure.description.contains(home.path))
        }
    }
}
