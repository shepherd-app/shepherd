import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing

@Suite("Cross-platform Projects model") @MainActor
struct RemoteLogicalProjectsModelTests {
    @Test func ownerQualifiedBusyStateAndRejectedDoubleSendsKeepUnknownOperationIdentity() async {
        let project = Project(name: "Sample")
        let first = LogicalProjectRef(home: .host(UUID()), id: project.id)
        let second = LogicalProjectRef(home: .host(UUID()), id: project.id)
        var requests: [(LogicalProjectRef, UUID)] = []
        var model: LogicalProjectsModel!
        model = LogicalProjectsModel(send: { _, _ in .projects([project]) }, pushed: { _ in [project] }, runtime: { ref, _, request in
            guard case .message(let operation, _, _) = request else { throw LogicalProjectsError("test", "Unexpected request") }
            requests.append((ref, operation))
            if requests.count == 1 {
                #expect(model.busy == [first])
                #expect(await model.sendMessage(first, text: "Different") == false)
                #expect(await model.sendMessage(second, text: "Other owner"))
                throw RemoteHostClientError.outcomeUnknown(message: "Reply lost")
            }
            return project
        })
        #expect(await model.sendMessage(first, text: "Original") == false)
        #expect(await model.sendMessage(first, text: "Original"))
        #expect(requests.map(\.0) == [first, second, first])
        #expect(requests[0].1 == requests[2].1, "An overlapping refused send must not replace the ambiguous operation")
        #expect(model.busy.isEmpty)
    }

    /// The coordinator's turn writes after the page last heard the owner, so the person's message first carries a revision the owner
    /// moved past. It is refused (nothing applied) and lands once against the re-read revision, under the same operation. An owner
    /// that keeps moving ends in the refusal: the message is tried only once more.
    @Test(arguments: [false, true])
    func aMessageRefusedAsStaleIsSentExactlyOnceAgainstTheOwnersRevision(keepsMoving: Bool) async throws {
        let ref = LogicalProjectRef(home: .host(UUID()), id: ProjectID())
        let shown = Project(id: ref.id, name: "Sample", revision: 4)
        var owner = shown
        owner.revision = 5
        var attempts: [(revision: UInt64, operation: UUID)] = []
        let model = LogicalProjectsModel(send: { _, request in
            guard case .list = request else { throw LogicalProjectsError("test", "Unexpected request") }
            return .projects([owner])
        }, pushed: { _ in [shown] }, runtime: { _, revision, request in
            guard case .message(let operation, let text, _) = request else { throw LogicalProjectsError("test", "Unexpected request") }
            attempts.append((revision, operation))
            if keepsMoving { owner.revision += 1 }
            // The owner's fence refuses before it applies anything; it never dedupes here, so a second send would show.
            guard revision == owner.revision else { throw LogicalProjectsError("stale_project", "Refresh the Project before trying again.") }
            owner.messages.append(.init(id: operation, text: text))
            owner.revision += 1
            return owner
        })
        let sent = await model.sendMessage(ref, text: "Ship it")
        try #require(attempts.count == 2, "refused as stale, then tried once more")
        #expect(attempts[0].revision == 4 && attempts[1].revision == (keepsMoving ? 6 : 5))
        #expect(attempts[0].operation == attempts[1].operation, "the retry is the same operation")
        if keepsMoving {
            #expect(!sent && model.failure?.stale == true && owner.messages.isEmpty)
        } else {
            #expect(sent && model.failure == nil)
            #expect(owner.messages.map(\.text) == ["Ship it"], "sent exactly once")
            #expect(model.project(ref)?.revision == 6)
        }
        #expect(model.busy.isEmpty)
    }

    /// An owner that pushes summaries: lists read stubs, and opening the Project fetches the full
    /// record once (`.get`), after which the answer replaces the stub everywhere.
    @Test func summariesListAsStubsAndEnsureFullFetchesTheRecordOnce() async throws {
        var full = Project(name: "Sample", revision: 3)
        full.memory = [.init(text: "a remembered fact", source: "Task task-0", createdAt: 1)]
        full.messages = [.init(id: UUID(), text: "hello", phase: .delivered)]
        full.messages[0].humanSubmitted = true
        let summary = LogicalProjectSummary(full)
        let home = LogicalProjectHome.host(UUID())
        let ref = LogicalProjectRef(home: home, id: full.id)
        var gets = 0
        let model = LogicalProjectsModel(send: { _, request in
            guard case .get(let id) = request, id == full.id else { throw LogicalProjectsError("test", "Unexpected request") }
            gets += 1
            return .project(full)
        }, pushed: { _ in [] }, pushedSummaries: { _ in [summary] })
        #expect(model.list(home).first?.id == full.id)
        #expect(model.project(ref)?.memory.isEmpty == true, "a stub carries no memory texts")
        #expect(model.project(ref)?.messages.isEmpty == true)

        await model.ensureFull(ref)
        await model.ensureFull(ref)
        #expect(gets == 1)
        #expect(model.project(ref)?.memory.map(\.text) == ["a remembered fact"])
        #expect(model.list(home).first?.messages.count == 1)

        var pushedGets = 0
        let pushedModel = LogicalProjectsModel(send: { _, _ in pushedGets += 1; throw LogicalProjectsError("test", "Unexpected") },
                                               pushed: { _ in [full] }, pushedSummaries: { _ in [summary] })
        await pushedModel.ensureFull(ref)
        #expect(pushedGets == 0)
    }


    @Test func retargetAndForgetDoNotReuseAnotherOwnersRevisionOrUnknownOperation() async {
        let ref = LogicalProjectRef(home: .host(UUID()), id: ProjectID())
        var pushed = Project(id: ref.id, name: "Old owner", revision: 9)
        var answered = pushed
        answered.revision = 12
        var operations: [UUID] = []
        let model = LogicalProjectsModel(send: { _, _ in .projects([answered]) }, pushed: { _ in [pushed] }, runtime: { _, _, request in
            guard case .message(let operation, _, _) = request else { throw LogicalProjectsError("test", "Unexpected request") }
            operations.append(operation)
            throw RemoteHostClientError.outcomeUnknown(message: "Reply lost")
        })
        await model.refresh(ref.home)
        #expect(model.project(ref)?.revision == 12)
        #expect(await model.sendMessage(ref, text: "Hello") == false)
        pushed = Project(id: ref.id, name: "Replacement", revision: 1)
        #expect(model.project(ref)?.ownerID == pushed.ownerID)
        #expect(model.project(ref)?.revision == 1)
        #expect(await model.sendMessage(ref, text: "Hello") == false)
        #expect(operations[0] != operations[1])
        model.forget(ref.home)
        #expect(await model.sendMessage(ref, text: "Hello") == false)
        #expect(operations[1] != operations[2])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func forgottenInFlightRequestCannotFinishOrUnlockItsReplacement(refused: Bool) async {
        let ref = LogicalProjectRef(home: .host(UUID()), id: ProjectID())
        let old = Project(id: ref.id, name: "Old owner", revision: 40)
        var pushed = old
        let arrivals = AsyncStream<Void>.makeStream()
        let firstReplies = AsyncStream<Result<Project, LogicalProjectsError>>.makeStream()
        let secondReplies = AsyncStream<Result<Project, LogicalProjectsError>>.makeStream()
        defer { arrivals.continuation.finish(); firstReplies.continuation.finish(); secondReplies.continuation.finish() }
        var calls = 0
        let model = LogicalProjectsModel(send: { _, _ in .projects([pushed]) }, pushed: { _ in [pushed] }, runtime: { _, _, _ in
            calls += 1
            var replies = (calls == 1 ? firstReplies.stream : secondReplies.stream).makeAsyncIterator()
            arrivals.continuation.yield(())
            guard let result = await replies.next() else { throw CancellationError() }
            return try result.get()
        })
        var arrived = arrivals.stream.makeAsyncIterator()
        let first = Task { await model.sendMessage(ref, text: "Old draft") }
        _ = await arrived.next()
        model.forget(ref.home)
        pushed = Project(id: ref.id, name: "Replacement", revision: 1)
        let second = Task { await model.sendMessage(ref, text: "New draft") }
        _ = await arrived.next()
        firstReplies.continuation.yield(refused ? .failure(.init("stale_project", "Old reply")) : .success(old))
        #expect(await first.value == false)
        #expect(model.busy.contains(ref), "An obsolete completion must not unlock the replacement mutation")
        #expect(model.failure == nil)
        var accepted = pushed; accepted.revision = 2
        secondReplies.continuation.yield(.success(accepted))
        #expect(await second.value)
        #expect(model.busy.isEmpty)
        #expect(model.project(ref) == accepted)
    }
}
