import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("A harness's offered models")
struct HarnessOfferTests {
    private final class Flaky: AgentHarness, @unchecked Sendable {
        let id = AgentEngine.kestrel
        let name = "Kestrel"
        let note = "Experimental"
        var listed: ModelListing?
        var fallback: ModelListing?
        var asks = 0

        func models() throws -> ModelListing {
            asks += 1
            guard let listed else {
                if let fallback { throw HarnessModelsUnlisted(reason: CocoaError(.fileReadUnknown), offering: fallback) }
                throw CocoaError(.fileReadUnknown)
            }
            return listed
        }

        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: [], env: [:]) }
    }

    @Test func aFailedListingKeepsTheLastOneAndAsksAgainSoon() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        var now = Date(timeIntervalSince1970: 0)
        func ids() -> [String] { offer.models(of: harness, clock: { now }).models }

        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        #expect(ids() == ["acme/large"])
        harness.listed = nil
        now += 61
        #expect(ids() == ["acme/large"], "the last good list stands in")
        now += 5
        #expect(ids() == ["acme/large"] && harness.asks == 2, "the failure isn't asked again at once")
        harness.listed = ModelListing(models: ["acme/small"], defaultModel: "acme/small")
        now += 6
        #expect(ids() == ["acme/small"], "but well within the minute")

        offer.invalidate(.kestrel)
        harness.listed = nil
        #expect(ids() == [], "an account change drops the old list")
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        now += 11
        #expect(ids() == ["acme/large"], "an empty failure is not kept for the minute")
    }

    @Test func aFailureOffersItsStandInsOnlyWithoutAnEarlierList() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/harness-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        let harness = Flaky()
        var now = Date(timeIntervalSince1970: 0)
        func ids() -> [String] { offer.models(of: harness, clock: { now }).models }

        harness.fallback = ModelListing(models: ["acme/default"], defaultModel: "acme/default")
        #expect(ids() == ["acme/default"])
        harness.listed = ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        now += 11
        #expect(ids() == ["acme/large"], "stand-ins are asked about again soon")
        harness.listed = nil
        now += 61
        #expect(ids() == ["acme/large"], "a good list is not replaced by stand-ins")
    }
}
