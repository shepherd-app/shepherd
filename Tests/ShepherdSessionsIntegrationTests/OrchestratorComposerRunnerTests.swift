import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// What the lead's pi is actually told: the pictures with the prompt, and, for a session that is resumed,
/// the chosen model and level before it. The stub records every line it reads.
@Suite("Orchestrator composer runner", .integrationTimeLimit)
struct OrchestratorComposerRunnerTests {
    final class Fixture: @unchecked Sendable {
        let root: URL
        let pi: PiSetup
        let queue = DispatchQueue(label: "test.orchestrator.composer")
        let runner: OrchestratorRunner
        let cwd: String

        init() throws {
            try StubPi.installAsEngine()
            root = try makeScratchDirectory("composer-runner")
            pi = PiSetup(engine: PiSetup.app.engine, home: root.appendingPathComponent("support/pi"), userHome: root.path)
            try #require(pi.prepare() == nil)
            let extensionPath = root.appendingPathComponent("orchestrator.ts").path
            try Data("// stand-in\n".utf8).write(to: URL(fileURLWithPath: extensionPath))
            runner = OrchestratorRunner(queue: queue, setup: pi, socket: root.appendingPathComponent("s.sock").path, extensionPath: { extensionPath })
            cwd = root.appendingPathComponent("lead", isDirectory: true).path
            try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func log(_ name: String) -> URL { root.appendingPathComponent(name) }

        /// One lead turn on session `session`, watched through `log`.
        func turn(_ agent: AgentID, session: String = "lead-session", model: String? = nil, thinking: String? = nil, tier: ServiceTier? = nil,
                  reassert: Bool = false, images: [NativeImage] = [], prompt: String = "hello", log: String) async -> Result<String, Error> {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.runner.extraEnvironment = ["STUB_PI_LOG": self.log(log).path]
                    do {
                        try self.runner.start(agent: agent, session: session, cwd: self.cwd, model: model, thinking: thinking, serviceTier: tier,
                                              reassert: reassert, images: images, lead: true, prompt: prompt) { continuation.resume(returning: $0) }
                    } catch { continuation.resume(returning: .failure(error)) }
                }
            }
        }

        func lines(_ log: String) -> [[String: Any]] {
            guard let data = try? Data(contentsOf: self.log(log)) else { return [] }
            return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        }

        func kinds(_ log: String) -> [String] { lines(log).compactMap { $0["type"] as? String } }
    }

    @Test func aResumedLeadSessionIsToldItsModelAndLevelThenGetsThePromptWithItsPictures() async throws {
        let fixture = try Fixture()
        let first = AgentID(), second = AgentID()
        _ = try await fixture.turn(first, log: "first.log").get()
        #expect(!fixture.kinds("first.log").contains("set_model"), "no choice, nothing to say")

        let picture = OrchestratorComposerTests.image(bytes: 3_000)
        _ = try await fixture.turn(second, model: "anthropic/claude-opus-4-5", thinking: "high", reassert: true, images: [picture],
                                   log: "second.log").get()
        let kinds = fixture.kinds("second.log")
        let model = try #require(kinds.firstIndex(of: "set_model")), level = try #require(kinds.firstIndex(of: "set_thinking_level"))
        let prompt = try #require(kinds.firstIndex(of: "prompt"))
        #expect(model < level && level < prompt)
        let set = fixture.lines("second.log")
        #expect(set[model]["provider"] as? String == "anthropic" && set[model]["modelId"] as? String == "claude-opus-4-5")
        #expect(set[level]["level"] as? String == "high")
        let images = try #require(set[prompt]["images"] as? [[String: Any]])
        #expect(images.count == 1 && images[0]["mimeType"] as? String == "image/png")
        #expect(images[0]["data"] as? String == picture.data.base64EncodedString())
        #expect(fixture.kinds("second.log").contains("stub-images"))
        let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == second.rawValue })
        func value(after flag: String) -> String? { launch.argv.drop { $0 != flag }.dropFirst().first }
        #expect(value(after: "--thinking") == "high")
        #expect(value(after: "--session-id") == "lead-session", "the same session, resumed")
    }

    @Test func aModelPiRefusesEndsTheTurnBeforeAnyPromptNeverFallingBack() async throws {
        let fixture = try Fixture()
        let result = await fixture.turn(AgentID(), model: "openai/gpt-5", reassert: true, images: [OrchestratorComposerTests.image()],
                                        log: "refused.log")
        guard case .failure(let error) = result, case .rejected(let message)? = error as? OrchestratorTurnFailure else {
            Issue.record("Expected a refusal, got \(result)"); return
        }
        #expect(message.contains("switch to openai/gpt-5"))
        #expect(fixture.kinds("refused.log").contains("set_model") && !fixture.kinds("refused.log").contains("prompt"))
    }

    @Test func fastSpeedReachesOnlyThisTurnsPiAndLeavesNoFileBehind() async throws {
        let fixture = try Fixture()
        let agent = AgentID()
        _ = try await fixture.turn(agent, tier: .fast, log: "fast.log").get()
        let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue })
        let file = try #require(ServiceTierFile.url(for: agent, in: fixture.pi.files))
        #expect(launch.env[ServiceTierExtension.environmentKey] == file.path)
        let reads = fixture.lines("fast.log").filter { $0["type"] as? String == "stub-service-tier" }
        #expect(reads.first?["content"] as? String == #"{"tier":"fast"}"#, "written before pi started")
        #expect(!FileManager.default.fileExists(atPath: file.path), "removed when the turn is over")

        let standard = AgentID()
        _ = try await fixture.turn(standard, tier: .standard, log: "standard.log").get()
        let other = try #require(StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == standard.rawValue })
        #expect(other.env[ServiceTierExtension.environmentKey] == nil)
        #expect(ServiceTierFile.url(for: standard, in: fixture.pi.files).map { !FileManager.default.fileExists(atPath: $0.path) } == true)
    }
}

/// From a paired viewer, over the remote protocol, to the lead's pi.
@Suite("Orchestrator composer transport", .integrationTimeLimit)
struct OrchestratorComposerTransportTests {
    static let model = "anthropic/claude-opus-4-5"

    @Test func aComposedMessageCrossesTheWireAndStartsTheLeadOnTheChosenModelAndLevel() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true, modelCatalog: {
            ModelListing(models: [Self.model, "anthropic/claude-haiku-4-5"], defaultModel: "anthropic/claude-haiku-4-5")
        })
        defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        #expect(viewer.supports(.orchestratorComposer))
        let lead = OrchestratorID()
        let picture = OrchestratorComposerTests.image(bytes: 20_000)
        let compose = OrchestratorRequest.compose(lead, operationID: UUID(), expectedRevision: 0, text: "hello", images: [picture],
                                                  model: Self.model, thinking: "high", serviceTier: nil)
        let accepted = try await viewer.orchestrators(compose)
        #expect(accepted.leads.first?.model == Self.model && accepted.leads.first?.thinking == "high")
        #expect(accepted.entries.last?.text == "hello\n\n1 image attached")
        try await eventually("the lead's answer") {
            let state = try await viewer.orchestrators(.read(lead))
            if let failure = state.entries.last(where: { $0.kind == .failure }) { throw OrchestrationError(failure.text) }
            return state.entries.contains { $0.kind == .lead }
        }
        let launch = try #require(StubPi.launches().last { $0.env["SHEPHERD_ORCHESTRATOR_ROLE"] == "lead" && $0.argv.contains("high") })
        #expect(launch.argv.drop { $0 != "--model" }.dropFirst().first == Self.model)
        // A viewer that asks for something the host does not offer is refused with nothing kept.
        let refused = OrchestratorRequest.compose(lead, operationID: UUID(), expectedRevision: accepted.leads.first?.revision ?? 0, text: "x",
                                                  images: [], model: "nope/none", thinking: nil, serviceTier: nil)
        await #expect(throws: (any Error).self) { _ = try await viewer.orchestrators(refused) }
    }
}
