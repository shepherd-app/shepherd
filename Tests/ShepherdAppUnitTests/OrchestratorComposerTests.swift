import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdApp

/// What the shared composer is given for one Orchestrator lead (`OrchestratorComposer.wiring`): sends and model, reasoning and speed
/// picks belong to the lead the composer was made for, whichever lead is open when they run.
@Suite("Orchestrator composer wiring") @MainActor
struct OrchestratorComposerTests {
    private static let catalog = ModelListing(
        models: ["anthropic/claude-sonnet-4-5", "openai/gpt-5", "acme/text-only"], defaultModel: "anthropic/claude-sonnet-4-5",
        serviceTiers: ["openai/gpt-5": ["standard", "fast"]], withoutImages: ["acme/text-only"])

    @MainActor private final class Host {
        var requests: [OrchestratorRequest] = []
        func transport(_ request: OrchestratorRequest) async throws -> OrchestratorResult {
            requests.append(request)
            return OrchestratorResult()
        }
        var composes: [OrchestratorRequest] { requests.filter { if case .compose = $0 { true } else { false } } }
        var sends: [OrchestratorRequest] {
            requests.filter { switch $0 { case .compose, .message: true; default: false } }
        }
    }

    private func make(catalog: ModelListing? = OrchestratorComposerTests.catalog) -> (OrchestratorClient, Host) {
        let host = Host()
        return (OrchestratorClient(transport: { try await host.transport($0) }, catalog: catalog), host)
    }

    private let png = NativeImage(mimeType: "image/png", data: Data([1, 2, 3]))

    @Test func picksAndSendsAfterAnotherLeadOpenedChangeNothing() async {
        let (client, host) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        client.select(a)
        let wiring = OrchestratorComposer.wiring(client: client, lead: a)
        let model = wiring.model
        client.select(b)
        #expect(await model?.choose("openai/gpt-5", nil) == false)
        #expect(await model?.chooseThinking?("high") == false)
        #expect(model?.speed?.choose(.fast) == false)
        #expect(await wiring.send("hello", [png]) == false)
        #expect(client.composerModel == "anthropic/claude-sonnet-4-5", "the open lead's model is untouched")
        client.select(a)
        #expect(client.composerModel == "anthropic/claude-sonnet-4-5" && client.composerThinking == nil, "so is the lead it was made for")
        #expect(host.sends.isEmpty, "nothing was sent")
    }

    @Test func aPickRidesTheNextMessageToItsOwnLeadOnly() async {
        let (client, host) = make()
        let a = OrchestratorID()
        client.select(a)
        let wiring = OrchestratorComposer.wiring(client: client, lead: a)
        #expect(await wiring.model?.choose("openai/gpt-5", nil) == true)
        #expect(await wiring.model?.chooseThinking?("high") == true)
        #expect(client.composerModel == "openai/gpt-5" && client.composerThinking == "high")
        #expect(await wiring.send("Use it", []) == true)
        guard case .compose(let lead, _, _, let text, let images, let model, let thinking, _)? = host.composes.first else {
            Issue.record("the pick did not travel with the message: \(host.requests)")
            return
        }
        #expect(lead == a && text == "Use it" && images.isEmpty && model == "openai/gpt-5" && thinking == "high")
    }

    @Test func speedIsOfferedOnlyWhereTheModelOffersIt() {
        let (client, _) = make()
        let a = OrchestratorID()
        client.select(a)
        #expect(OrchestratorComposer.wiring(client: client, lead: a).model?.speed?.offered.count ?? 0 <= 1, "Speed stays hidden for a model with one tier")
        #expect(client.chooseModel("openai/gpt-5", thinking: nil))
        let speed = OrchestratorComposer.wiring(client: client, lead: a).model?.speed
        #expect(speed?.offered == [.standard, .fast] && speed?.current == .standard)
        #expect(speed?.choose(.fast) == true)
        #expect(OrchestratorComposer.wiring(client: client, lead: a).model?.speed?.current == .fast)
    }

    @Test func anOlderHostGetsTextOnlyAndNoModelControls() {
        let (client, _) = make(catalog: nil)
        let a = OrchestratorID()
        client.select(a)
        let wiring = OrchestratorComposer.wiring(client: client, lead: a)
        #expect(wiring.model == nil && !wiring.carriesImages)
    }

    @Test func aTextOnlyModelTakesNoImages() {
        let (client, _) = make()
        let a = OrchestratorID()
        client.select(a)
        #expect(OrchestratorComposer.wiring(client: client, lead: a).carriesImages)
        #expect(client.chooseModel("acme/text-only", thinking: nil))
        #expect(!OrchestratorComposer.wiring(client: client, lead: a).carriesImages)
    }

    @Test func eachLeadKeepsItsOwnInputAcrossAReplacementModel() {
        let (client, _) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        let model = OrchestratorsModel(client: client, host: RemoteHostClient())
        let input = model.input(for: a)
        #expect(model.input(for: a) === input && model.input(for: b) !== input)
        let picture = ImageAttachment(name: "sketch.png", image: NativeImage(mimeType: "image/png", data: Data([1])))
        input.attachments.add([(picture.name, picture)])
        let next = OrchestratorsModel(client: client, host: RemoteHostClient(), carrying: model)
        #expect(next.input(for: a) !== input)
        input.attachments.removeAll() // The old connection acknowledges Send after replacement.
        #expect(next.input(for: a).attachments.items == [picture])
        #expect(next.input(for: b).attachments.items.isEmpty)
    }
}
