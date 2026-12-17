import SwiftUI
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
@testable import ShepherdApp

@Suite("Orchestrator previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled))
@MainActor
struct OrchestratorPreviewTests {
    @Test func conversationAndEvidence() async throws {
        let lead = OrchestratorSummary(name: "Atlas delivery", revision: 15, working: 2)
        let team = [OrchestratorEngineer(name: "Rowan", expertise: "Notifications"),
                    OrchestratorEngineer(name: "Kai", expertise: "Regression tests"),
                    OrchestratorEngineer(name: "Ari", expertise: "Release testing")]
        let initiative = OrchestratorInitiative(title: "Notifications")
        let titles = ["Ignore replayed notifications", "Check reconnects on iPhone", "Prepare the release build"]
        let work = team.enumerated().map { index, engineer in
            OrchestratorAssignment(engineerID: engineer.id, initiativeID: index < 2 ? initiative.id : nil,
                                   spaceID: SpaceID(), title: titles[index], phase: index == 0 ? .reported : .running)
        }
        let replay = work[0]
        let thread = OrchestratorResult(leads: [lead], engineers: team, initiatives: [initiative], assignments: work, entries: [
            .init(kind: .person, text: "I got the same notification twice when I went back online. Can you fix it?"),
            .init(kind: .lead, text: "Rowan found the cause. Reconnecting replays the last delivery, and the phone treats it as a new one."),
            .init(kind: .person, text: "Will that delay new notifications?"),
            .init(kind: .lead, text: "No. We check the delivery ID instead of waiting. Rowan’s replay test now shows one alert. Kai is checking the same case on iPhone.")
        ])
        let listing = ModelListing(models: ["anthropic/claude-sonnet-4-5", "openai/gpt-5"], defaultModel: "anthropic/claude-sonnet-4-5",
                                   serviceTiers: ["openai/gpt-5": ["standard", "fast"]])
        let client = OrchestratorClient(transport: { request in
            switch request {
            case .list: return .init(leads: [lead])
            case .read(lead.id): return thread
            case .history(lead.id, replay.id, _): return .init(entries: [
                .init(kind: .instruction, text: "Check delivery IDs across reconnects.", assignmentID: replay.id, attemptID: replay.attemptID),
                .init(kind: .evidence, text: "ReplayTests: two deliveries with one ID produced one alert. Two different IDs produced two alerts.", assignmentID: replay.id, attemptID: replay.attemptID)
            ])
            default: throw PreviewError("Inspector attempted an unexpected command")
            }
        }, catalog: listing)
        let model = OrchestratorsModel(client: client, host: RemoteHostClient())
        func render(_ name: String) async throws {
            await client.refresh()
            try await Preview.renderMatrix("orchestrator-\(name)", size: CGSize(width: 1160, height: 820), scales: [1]) {
                OrchestratorPage(model: model, chrome: .init()).background(Color.sh.bgWindow)
            }
        }
        // The lead's composer is the thread composer, with the host's model, reasoning and speed (Speed shows for gpt-5).
        model.newLead()
        #expect(client.chooseModel("openai/gpt-5", thinking: "high") && client.chooseServiceTier(.fast))
        try await render("blank")
        model.select(lead.id)
        try await render("work")
        model.inspect(replay.id)
        try await render("evidence")
        #expect(client.error == nil && client.inspection?.entries.count == 2)
    }
}
