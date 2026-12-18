import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Orchestrator native thread transport", .integrationTimeLimit)
struct OrchestratorThreadTests {
    @MainActor @Test(arguments: [false, true])
    func olderEvidenceKeepsItsAssignmentAfterRefresh(engineer: Bool) async throws {
        let lead = OrchestratorSummary(name: "Release")
        let job = OrchestratorAssignment(engineerID: .init(), spaceID: .init(), title: "Review", phase: .verified)
        let scope = engineer ? job.id : nil
        let first = OrchestratorEntry(kind: .evidence, text: "Checked", assignmentID: job.id, attemptID: job.attemptID)
        let latest = OrchestratorEntry(kind: .evidence, text: first.text, assignmentID: engineer ? job.id : .init())
        let update = OrchestratorEntry(kind: .progress, text: "Reviewed", assignmentID: job.id)
        var newest = [latest]
        var pages = 0
        let client = OrchestratorClient { request in
            switch request {
            case .list: return .init(leads: [lead])
            case .read(lead.id) where engineer: return .init(leads: [lead], assignments: [job])
            case .read(lead.id), .history(lead.id, job.id, nil):
                return .init(leads: [lead], assignments: [job], entries: newest, before: latest.id)
            case .history(lead.id, scope, latest.id):
                pages += 1
                return .init(entries: [first])
            default: Issue.record("Unexpected viewer request"); return .init()
            }
        }
        client.select(lead.id)
        client.inspect(scope)
        await client.refresh()
        let store = client.threadStore(for: lead.id, assignmentID: scope)
        let request = client.threadRequest(for: lead.id, assignmentID: scope)
        let viewing = Task { await store.run(request: request) }
        defer { viewing.cancel() }
        try await eventuallyOnMain("newest evidence") { store.messages.count == 1 }
        await store.loadOlder()
        newest.append(update)
        await client.refresh()
        try await eventuallyOnMain("older evidence remains after a new entry") { store.messages.count == 3 }
        #expect(store.messages.map(\.entryID) == [first, latest, update].map { $0.id.uuidString })
        #expect(client.threadEntry(first.id, for: lead.id, assignmentID: scope) == first)
        #expect(client.threadEntry(latest.id, for: lead.id, assignmentID: scope) == latest)
        #expect(client.threadEntry(first.id, for: lead.id, assignmentID: engineer ? nil : job.id) == nil)
        #expect(pages == 1)
        client.select(.init())
        #expect(client.threadEntry(first.id, for: lead.id, assignmentID: scope) == nil)
    }

    /// The viewing connection never sends or periodically reloads the list. A separate viewer
    /// starts work, then the stub blocks twice until the native store has drawn each replacement.
    @MainActor @Test(arguments: [false, true])
    func aSecondViewerFollowsTheAssistantThroughSettlement(engineer: Bool) async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true)
        defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let author = try await remote.typed(); defer { author.disconnect() }
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let lead = OrchestratorID()
        let client = OrchestratorClient(client: viewer)
        #expect(client.supportsLiveThreads)
        client.select(lead)
        await client.refresh()
        let folder = remote.host.dir.appendingPathComponent("Atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let space = Space(name: "Atlas", path: folder.path)
        if engineer { try await remote.server.addSpace(space) }
        let prompt = engineer ? "stream fixture-delegate:\(space.id.rawValue)" : "slow"
        _ = try await author.orchestrators(.message(lead, operationID: UUID(), expectedRevision: 0, text: prompt))
        try await eventuallyOnMain("the committed lead or assignment without a poll") {
            engineer ? client.thread?.assignments.first?.phase == .running : client.thread?.stream != nil
        }
        var work: AssignmentID?
        if engineer {
            work = try #require(client.thread?.assignments.first?.id)
            client.inspect(work)
            await client.refresh()
        }
        let store = client.threadStore(for: lead, assignmentID: work)
        let request = client.threadRequest(for: lead, assignmentID: work)
        let viewing = Task { await store.run(request: request) }
        defer { viewing.cancel() }
        let partial = "Hello line\u{2028}sep"
        try await eventuallyOnMain("first text delta before message_end") {
            store.snapshot?.provisional.first?.blocks.first?.text == partial
        }
        let live = try #require(store.snapshot?.provisional.first)
        #expect(live.status == "streaming" && store.snapshot?.running == true)
        // Disconnect a real observer, leaving an unsent draft and this conversation
        // selected. Its replacement must catch up across the gap with no replay.
        let originalConnection = try await remote.typed()
        let original = OrchestratorClient(client: originalConnection)
        original.select(lead)
        original.inspect(work)
        await original.refresh()
        original.draft = "Keep this unsent"
        let originalPage = engineer ? original.inspection : original.thread
        #expect(originalPage?.stream?.entry.id.uuidString == live.entryID)
        originalConnection.disconnect()

        // A late reader rejoins at the same partial, while a legacy reader gets only
        // committed entries. Neither can disturb the first viewer's subscription.
        let joined = try await author.orchestrators(engineer ? .history(lead, assignmentID: work, before: nil) : .read(lead))
        #expect(joined.stream?.entry.id.uuidString == live.entryID && joined.stream?.entry.text == partial)
        let legacy = try await remote.typed(capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.orchestratorThreadsCapability })
        defer { legacy.disconnect() }
        let oldPage = try await legacy.orchestrators(engineer ? .history(lead, assignmentID: work, before: nil) : .read(lead))
        #expect(oldPage.stream == nil && !oldPage.entries.contains { $0.id.uuidString == live.entryID })
        let shown = store.snapshot?.messages.flatMap(\.blocks).map(\.text) ?? []
        #expect(shown.contains(engineer ? "fixture-delegate:stream" : "slow"))
        #expect(!shown.joined().contains("Before finishing this attempt"))
        let cwd = engineer ? folder : remote.host.dir.appendingPathComponent("orchestrators/\(lead.rawValue)")
        try Data().write(to: cwd.appendingPathComponent("continue-1"))
        let final = partial + " world"
        try await eventuallyOnMain("a replacement pushed while the tool is held") {
            store.snapshot?.provisional.first?.blocks.first?.text == final
        }
        #expect(store.snapshot?.provisional.map(\.entryID) == [live.entryID])
        let replacementConnection = try await remote.typed()
        defer { replacementConnection.disconnect() }
        let replacement = OrchestratorClient(client: replacementConnection)
        replacement.restoreSession(from: original)
        await replacement.refresh()
        #expect(replacement.selected == lead && replacement.inspecting == work)
        let restored = replacement.threadStore(for: lead, assignmentID: work)
        let resumed = Task { await restored.run(request: replacement.threadRequest(for: lead, assignmentID: work)) }
        defer { resumed.cancel() }
        try await eventuallyOnMain("the replacement viewer recovers the missed delta") {
            restored.snapshot?.provisional.first?.blocks.first?.text == final
        }
        #expect(restored.snapshot?.provisional.map(\.entryID) == [live.entryID])
        try Data().write(to: cwd.appendingPathComponent("continue-2"))
        try await eventuallyOnMain("one committed reply without a provisional twin") {
            store.snapshot?.provisional.isEmpty == true && store.snapshot?.running == false
                && store.snapshot?.messages.contains { $0.entryID == live.entryID } == true
        }
        let replies = store.snapshot?.messages.filter { $0.role == "assistant" } ?? []
        #expect(replies.map(\.entryID) == [live.entryID])
        #expect(replies.flatMap(\.blocks).map(\.text) == [final])
        try await eventuallyOnMain("the restored viewer settles from a push, without another refresh") {
            restored.snapshot?.provisional.isEmpty == true && restored.snapshot?.running == false
                && restored.messages.filter { $0.role == "assistant" } == replies
        }
        #expect(replacement.draft == "Keep this unsent")
    }

    @Test func settlePagesAllLeadProseAndRestartDropsOnlyUnfinishedOutput() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let initial = try #require(f.read().stream)
        f.owner.assistantText(f.lead, text: "Checking API_KEY=abcdefghijklmnop", intermediate: false)
        let draft = try #require(f.read().stream)
        #expect(draft.entry.id == initial.entry.id && draft.sequence > initial.sequence)
        #expect(draft.entry.text == "Checking [redacted]")
        f.owner.assistantText(f.lead, text: "Looking at replay.", intermediate: true)
        let replyID = try #require(f.read().stream?.entry.id)
        let full = String(repeating: "🌊x", count: 85_000)
        f.owner.finish(f.lead, result: .success(full))
        f.owner.assistantText(f.lead, text: "stale", intermediate: false)
        var page = try f.read()
        #expect(page.stream == nil && page.before != nil)
        var entries = page.entries
        while let cursor = page.before {
            page = try f.owner.request(.history(f.id, assignmentID: nil, before: cursor))
            #expect(page.stream == nil)
            entries = page.entries + entries
        }
        #expect(Set(entries.map(\.id)).count == entries.count)
        let prose = entries.filter { $0.kind == .lead }
        #expect(prose.first?.text == "Looking at replay.")
        #expect(prose.dropFirst().first?.id == replyID)
        #expect(prose.dropFirst().map(\.text).joined() == full)
        _ = try f.send("New work")
        guard case .launch(let launch) = f.effects.withValue({ $0.last }) else { Issue.record("No launch"); return }
        f.owner.assistantText(launch.turn.agent, text: "incomplete", intermediate: false)
        let recovered = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { _ in
            Issue.record("Recovery must not replay a turn")
        }
        let history = try recovered.request(.read(f.id))
        #expect(history.stream == nil && history.entries.last?.kind == .failure)
        #expect(!history.entries.contains { $0.text == "incomplete" })
        #expect(history.entries.contains { $0.id == prose.last?.id })
    }
}
