import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

@Suite("Orchestrator native adapter") @MainActor
struct OrchestratorThreadAdapterTests {
    @Test func imageOnlyMessagesAndLegacyNotesShowOneCount() {
        let scope = OrchestratorThreads.Scope(lead: .init(), assignment: nil)
        for raw in ["", "1 image attached", "Check this\n\n1 image attached"] {
            var entry = OrchestratorEntry(kind: .person, text: raw)
            entry.imageCount = 1
            let snapshot = OrchestratorThreads().snapshot(.init(entries: [entry]), scope: scope, team: nil, older: false)
            let blocks = snapshot.messages.first?.blocks ?? []
            #expect(blocks.first?.text == (raw.hasPrefix("Check") ? "Check this" : ""))
            #expect(blocks.map(\.kind) == [.text, .unsupportedImage])
        }
    }

    @Test func snapshotsAreLocalOlderPagesAreScopedAndNativeMutationsAreRefused() async throws {
        let lead = OrchestratorSummary(name: "Replay")
        let job = OrchestratorAssignment(engineerID: .init(), spaceID: .init(), title: "Watch retries", phase: .running)
        let first = OrchestratorEntry(kind: .instruction, text: "Review", assignmentID: job.id, attemptID: job.attemptID)
        let current = OrchestratorEntry(kind: .progress, text: "Reading", assignmentID: job.id, attemptID: job.attemptID)
        let live = OrchestratorEntry(kind: .engineer, text: "One", assignmentID: job.id, attemptID: job.attemptID)
        var reads = 0
        let client = OrchestratorClient { request in
            reads += 1
            switch request {
            case .list: return .init(leads: [lead])
            case .read(lead.id): return .init(leads: [lead], assignments: [job], entries: [.init(kind: .person, text: "Check")])
            case .history(lead.id, job.id, nil):
                var page = OrchestratorResult(entries: [current], before: current.id)
                page.stream = .init(lead: lead.id, entry: live, sequence: 0)
                return page
            case .history(lead.id, job.id, current.id): return .init(entries: [first])
            default: Issue.record("Unexpected host request"); return .init()
            }
        }
        client.select(lead.id)
        client.inspect(job.id)
        await client.refresh()
        let inbox = client.threadStore(for: lead.id)
        #expect(inbox === client.composerStore(for: lead.id))
        #expect(inbox !== client.threadStore(for: lead.id, assignmentID: job.id))
        let request = client.threadRequest(for: lead.id, assignmentID: job.id)
        guard case .snapshot(let page) = try await request(.snapshot()) else { Issue.record("No page"); return }
        #expect(page.supportedActions.isEmpty && page.running)
        #expect(page.messages.map(\.entryID) == [current.id.uuidString])
        #expect(page.provisional.map(\.entryID) == [live.id.uuidString])
        let unchanged = try await request(.snapshot(expectedSessionID: page.piSessionID, afterRevision: page.revision))
        guard case let .unchanged(session, generation, revision) = unchanged else { Issue.record("Expected local revision"); return }
        #expect(session == page.piSessionID && generation == page.generation && revision == page.revision)
        let abort = try await request(.abort(expectedSessionID: session, generation: generation, operationID: UUID()))
        guard case .failure("read_only", _) = abort else { Issue.record("Mutation not refused"); return }
        #expect(reads == 3)
        guard case .snapshot(let older) = try await request(.snapshot(expectedSessionID: page.piSessionID, beforeEntryID: page.olderCursor))
        else { Issue.record("Missing earlier page"); return }
        #expect(older.messages.first?.role == "user" && older.provisional.isEmpty && older.olderCursor == nil)
        #expect(older.messages.first?.entryID == first.id.uuidString && reads == 4)
        let inspector = client.threadStore(for: lead.id, assignmentID: job.id)
        let other = AssignmentID()
        client.inspect(other)
        #expect(client.threadStore(for: lead.id, assignmentID: other) !== inspector)
        client.inspect(job.id)
        #expect(client.threadStore(for: lead.id, assignmentID: job.id) === inspector)
        client.inspect(nil)
        guard case .failure(let code, _) = try await request(.snapshot()) else { Issue.record("Stale scope"); return }
        #expect(code == "stale_session" && reads == 4)
    }
}
