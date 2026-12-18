import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Which models an engineer may run on: an exact pin takes any model this host's pi offers, whichever
/// provider; an unpinned engineer stays on the default's provider; an absent pin waits and never falls back.
@Suite("Orchestrator model eligibility", .integrationTimeLimit)
struct OrchestratorModelEligibilityTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture

    static let anthropicDefault = ModelListing(models: ["anthropic/claude-lumen", "anthropic/claude-sprite", "openai-codex/gpt-quill"],
                                               defaultModel: "anthropic/claude-lumen")
    static let anthropicOnly = ModelListing(models: ["anthropic/claude-lumen", "anthropic/claude-sprite"],
                                            defaultModel: "anthropic/claude-lumen")

    private func space(_ f: Fixture, _ name: String) throws -> Space {
        let space = Space(name: name, path: f.root.appendingPathComponent(name).path)
        try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: false)
        return space
    }

    @discardableResult
    private func assign(_ f: Fixture, _ name: String, in space: Space, model: String? = nil, thinking: String? = nil) throws -> String {
        try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Scheduling", initiative: nil,
                                 spaceID: space.id, title: "Work for \(name)", prompt: "Do it", model: model, thinking: thinking),
                         agent: f.lead, spaces: [space])
    }

    private func job(_ f: Fixture, _ name: String) throws -> OrchestratorAssignment {
        try #require(try f.read().assignments.first { $0.title == "Work for \(name)" })
    }

    private func launches(_ f: Fixture, _ name: String) throws -> [OrchestratorOwner.Launch] {
        let id = try job(f, name).id
        return f.workers.filter { $0.turn.assignment == id }
    }

    @Test func pinsOnEitherProviderRunWithAnAnthropicDefault() throws {
        let f = try Fixture()
        f.owner.setModels(Self.anthropicDefault)
        let listing = try f.owner.tool(.team, agent: f.lead, spaces: [f.space])
        #expect(listing.contains("Models (pin any with model): anthropic/claude-lumen, anthropic/claude-sprite, openai-codex/gpt-quill\n"))
        #expect(listing.contains("Unpinned engineers use: anthropic/claude-lumen, anthropic/claude-sprite\n"))

        let reply = try assign(f, "Astra", in: f.space, model: "openai-codex/gpt-quill")
        #expect(!reply.contains("not in this Mac's model list"))
        try assign(f, "Fable", in: try space(f, "Borealis"), model: "anthropic/claude-sprite")
        try assign(f, "Unpinned", in: try space(f, "Cygnus"))
        #expect(try job(f, "Astra").phase == .running)
        #expect(try job(f, "Fable").phase == .running)
        #expect(try launches(f, "Astra").map(\.turn.model) == ["openai-codex/gpt-quill"])
        #expect(try launches(f, "Fable").map(\.turn.model) == ["anthropic/claude-sprite"])
        #expect(try launches(f, "Unpinned").map(\.turn.model) == ["anthropic/claude-lumen"], "Unpinned work stays on the default")
    }

    @Test func reasoningIsValidatedBeforeCommittingAndInheritedUnlessExplicitlyChanged() throws {
        let f = try Fixture()
        var catalog = Self.anthropicDefault
        catalog.withoutThinking = ["anthropic/claude-sprite"]
        catalog.thinkingLevels = ["openai-codex/gpt-quill": ["low", "xhigh"]]
        f.owner.setModels(catalog)
        let guide = try f.owner.tool(.team, agent: f.lead, spaces: [f.space])
        #expect(guide.contains("thinking (low, xhigh): openai-codex/gpt-quill"))
        #expect(guide.contains("thinking (off): anthropic/claude-sprite"))
        for (model, level) in [("anthropic/claude-sprite", "low"), ("openai-codex/gpt-quill", "high"),
                               ("missing/model", "unknown"), ("quill", "low"), ("/quill", "low"), ("codex/", "low")] {
            #expect(throws: OrchestrationError.self) { try assign(f, "Rae", in: f.space, model: model, thinking: level) }
        }
        #expect(try f.read().assignments.isEmpty && f.workers.isEmpty)
        try assign(f, "Rae", in: f.space, model: "openai-codex/gpt-quill", thinking: "xhigh")
        let first = try #require(f.workers.first)
        #expect(first.reassert && first.turn.thinking == "xhigh")
        f.owner.finish(first.turn.agent, result: .success("Done"))
        let done = try job(f, "Rae")
        func follow(_ model: String?, _ thinking: String?) throws {
            _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: done.id, prompt: "Again", model: model, thinking: thinking),
                                 agent: f.lead, spaces: [f.space])
        }
        #expect(throws: OrchestrationError.self) { try follow(nil, "high") }
        #expect(throws: OrchestrationError.self) { try follow("anthropic/claude-sprite", nil) }
        #expect(try job(f, "Rae") == done)
        try follow(nil, nil)
        let next = try #require(f.workers.last)
        #expect(next.reassert && next.turn.thinking == "xhigh" && next.turn.model == first.turn.model)
        f.owner.finish(next.turn.agent, result: .success("Done"))
        try follow("anthropic/claude-sprite", "off")
        let changed = try #require(f.workers.last)
        #expect(changed.reassert && changed.turn.thinking == "off" && changed.turn.model == "anthropic/claude-sprite")
        #expect(try job(f, "Rae").thinking == "off")
        #expect(f.workers.count == 3)
    }

    @Test func missingLevelOnRefreshDoesNotBlockAnotherWriterAndWakesOnlyWhenExactPairArrives() throws {
        let f = try Fixture()
        f.owner.setModels(Self.anthropicOnly)
        try assign(f, "Rae", in: f.space, model: "openai-codex/gpt-quill", thinking: "xhigh")
        var catalog = Self.anthropicDefault
        f.owner.setModels(catalog)
        #expect(try job(f, "Rae").detail.contains("xhigh"))
        try assign(f, "Writer", in: f.space, thinking: "high")
        let writer = try #require(f.workers.first)
        #expect(writer.turn.model == "anthropic/claude-lumen" && writer.turn.thinking == "high")
        f.owner.finish(writer.turn.agent, result: .success("Done"))
        #expect(try job(f, "Rae").phase == .waiting)
        catalog.thinkingLevels = ["openai-codex/gpt-quill": ["low", "xhigh"]]
        f.owner.setModels(catalog)
        f.owner.setModels(catalog)
        #expect(try launches(f, "Rae").map(\.turn.thinking) == ["xhigh"])
    }

    @Test func anAbsentPinWaitsWithFeedbackThenWakesOnceOnRefresh() throws {
        let f = try Fixture()
        f.owner.setModels(Self.anthropicOnly)
        let reply = try assign(f, "Astra", in: f.space, model: "openai-codex/gpt-quill")
        #expect(reply.contains("openai-codex/gpt-quill is not in this Mac's model list"))
        #expect(reply.contains("Available: anthropic/claude-lumen, anthropic/claude-sprite."))
        let waiting = try job(f, "Astra")
        #expect(waiting.phase == .waiting)
        #expect(waiting.detail.contains("not in this Mac's model list") && waiting.detail.contains("reassign"))
        #expect(f.workers.isEmpty)

        f.owner.setModels(Self.anthropicOnly)
        #expect(f.workers.isEmpty, "A refresh without the model leaves it waiting")
        #expect(try job(f, "Astra").phase == .waiting)

        f.owner.setModels(Self.anthropicDefault)
        #expect(try launches(f, "Astra").map(\.turn.model) == ["openai-codex/gpt-quill"])
        #expect(try job(f, "Astra").phase == .running)
        f.owner.setModels(Self.anthropicDefault)
        f.owner.setModels(Self.anthropicOnly)
        #expect(f.workers.count == 1, "Later refreshes never relaunch a delivered turn")
    }

    @Test func aPinThatArrivesWhileItsSpaceIsBusyQueuesBehindTheWriter() throws {
        let f = try Fixture()
        f.owner.setModels(Self.anthropicOnly)
        try assign(f, "Fable", in: f.space)
        try assign(f, "Astra", in: f.space, model: "openai-codex/gpt-quill")
        #expect(try job(f, "Astra").phase == .waiting)

        f.owner.setModels(Self.anthropicDefault)
        #expect(f.workers.count == 1)
        #expect(try job(f, "Astra").phase == .queued)

        f.owner.finish(try #require(f.workers.first).turn.agent, result: .success("Reported"))
        #expect(try launches(f, "Astra").map(\.turn.model) == ["openai-codex/gpt-quill"])
        #expect(f.workers.count == 2)
    }

    @Test func aHeldTeamDoesNotWakeWhenThePinArrives() throws {
        let f = try Fixture()
        f.owner.setModels(Self.anthropicOnly)
        try assign(f, "Fable", in: try space(f, "Borealis"))
        try assign(f, "Astra", in: f.space, model: "openai-codex/gpt-quill")
        f.owner.finish(try #require(f.workers.first).turn.agent, result: .failure(OrchestratorTurnFailure.exitUnconfirmed))
        f.owner.setModels(Self.anthropicDefault)
        #expect(f.workers.count == 1)
        #expect(try job(f, "Astra").phase == .waiting)
    }
}
