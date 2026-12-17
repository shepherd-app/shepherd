import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdApp

/// The Mac's Orchestrator selection over a client whose send is still pending: switching away never brings an accepted message back.
@Suite("Orchestrator drafts") @MainActor
struct OrchestratorDraftTests {
    /// A host that holds its first message until `accept()`, with no clock.
    @MainActor private final class Host {
        var sent: [UUID] = []
        var fail = false
        private var held: CheckedContinuation<Void, Never>?

        func transport(_ request: OrchestratorRequest) async throws -> OrchestratorResult {
            if case .message(_, let operation, _, _) = request {
                sent.append(operation)
                if sent.count == 1 { await withCheckedContinuation { held = $0 } }
                if fail { throw Failure() }
            }
            return OrchestratorResult()
        }

        struct Failure: Error {}
        func arrived() async { while held == nil { await Task.yield() } }
        func accept() { held?.resume(); held = nil }
    }

    private func make() -> (OrchestratorsModel, Host) {
        let host = Host()
        let client = OrchestratorClient(transport: { try await host.transport($0) })
        return (OrchestratorsModel(client: client, host: RemoteHostClient()), host)
    }

    @Test func anAcceptedDraftDoesNotReturnAndTheOtherLeadsDraftStays() async {
        let (model, host) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        model.select(a)
        model.client.draft = "Start the build"
        let send = Task { @MainActor in await model.client.send() }
        await host.arrived()
        model.select(b)
        model.client.draft = "Keep this draft"
        host.accept()
        await send.value
        model.select(a)
        #expect(model.client.draft == "")
        await model.client.send()
        #expect(host.sent.count == 1)
        model.select(b)
        #expect(model.client.draft == "Keep this draft")
    }

    @Test func aNewDraftWrittenWhileTheOldOneIsPendingIsKept() async {
        let (model, host) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        model.select(a)
        model.client.draft = "Start the build"
        let send = Task { @MainActor in await model.client.send() }
        await host.arrived()
        model.select(b)
        model.select(a)
        model.client.draft = "Then run the tests"
        host.accept()
        await send.value
        model.select(b)
        model.select(a)
        #expect(model.client.draft == "Then run the tests")
    }

    @Test func aRejectedSendKeepsTheDraftAndRetriesTheSameOperation() async {
        let (model, host) = make()
        host.fail = true
        let a = OrchestratorID(), b = OrchestratorID()
        model.select(a)
        model.client.draft = "Start the build"
        let send = Task { @MainActor in await model.client.send() }
        await host.arrived()
        model.select(b)
        host.accept()
        await send.value
        model.select(a)
        #expect(model.client.draft == "Start the build")
        host.fail = false
        await model.client.send()
        #expect(host.sent.count == 2 && host.sent[0] == host.sent[1])
        #expect(model.client.draft == "")
    }

    @Test func aReplacementModelCarriesTheDraftsAndStillRetriesTheSameOperation() async {
        let (model, host) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        model.select(a)
        model.client.draft = "Start the build"
        let send = Task { @MainActor in await model.client.send() }
        await host.arrived()
        model.select(b)
        model.client.draft = "Keep this draft"
        let next = OrchestratorsModel(client: OrchestratorClient(transport: { try await host.transport($0) }),
                                      host: RemoteHostClient(), carrying: model)
        host.accept()
        await send.value
        #expect(next.client.draft == "Keep this draft")
        next.select(a)
        #expect(next.client.draft == "Start the build")
        await next.client.send()
        #expect(host.sent.count == 2 && host.sent[0] == host.sent[1])
        next.select(b)
        #expect(next.client.draft == "Keep this draft")
    }
}
