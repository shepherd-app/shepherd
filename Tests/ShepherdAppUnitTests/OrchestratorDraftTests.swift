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

    @Test func unsentLeadsStayReachableAndEachConversationKeepsItsOwnPlace() throws {
        let (model, _) = make()
        let a = OrchestratorID(), b = OrchestratorID()
        let client = model.client
        model.select(a)
        client.draft = "Review the last build"
        model.newLead()
        let empty = try #require(client.selected)
        model.select(b)
        let rows = model.leadRows(showing: true)
        #expect(rows.map(\.id) == [b, a])
        #expect(rows.last?.summary == "Draft")
        #expect(!rows.contains { $0.id == empty })
        model.select(a)
        #expect(client.draft == "Review the last build")
        let work = AssignmentID()
        let place = ThreadBookmark.Place(rowID: "older", top: -18)
        model.bookmark(for: .init(lead: a, assignment: work)).saved = place
        #expect(model.bookmark(for: .init(lead: a, assignment: nil)).saved == nil)
        #expect(model.bookmark(for: .init(lead: b, assignment: work)).saved == nil)
        model.select(b)
        let (replacement, _) = make()
        let reconnected = OrchestratorsModel(client: replacement.client, host: RemoteHostClient(), carrying: model)
        #expect(reconnected.leadRows(showing: true).map(\.id) == [b, a])
        #expect(reconnected.bookmark(for: .init(lead: a, assignment: work)).saved == place)
    }

    @Test func equalNotesStillResolveToDistinctAssignmentCardsInANativeTurn() async throws {
        let first = OrchestratorEntry(kind: .evidence, text: "Checked", assignmentID: .init())
        let second = OrchestratorEntry(kind: .evidence, text: "Checked", assignmentID: .init())
        let lead = OrchestratorSummary(name: "Build")
        let client = OrchestratorClient { request in
            if case .list = request { return .init(leads: [lead]) }
            return .init(leads: [lead], entries: [first, .init(kind: .lead, text: "**More**"), second])
        }
        client.select(lead.id)
        await client.refresh()
        let model = OrchestratorsModel(client: client, host: RemoteHostClient())
        let style = OrchestratorThreadStyle(model: model, conversation: .init(lead: lead.id, assignment: nil))
        let store = client.threadStore(for: lead.id)
        guard case .snapshot(let snapshot) = try await client.threadRequest(for: lead.id)(.snapshot()) else {
            Issue.record("Expected a native snapshot")
            return
        }
        store.preview(snapshot)
        let row = try #require(store.listRows.first)
        let sources = OrchestratorThreadStyle.noteIDs(row)
        let linked = try #require(row.presentation).items.compactMap { item in sources[item.id].flatMap(style.entry) }
        #expect(linked.map(\.assignmentID) == [first.assignmentID, second.assignmentID])
        #expect(OrchestratorComposer.wiring(client: client, lead: lead.id).inboxOnly)
        #expect(snapshot.supportedActions.isEmpty, "The lead composer must not require a native mutation")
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
