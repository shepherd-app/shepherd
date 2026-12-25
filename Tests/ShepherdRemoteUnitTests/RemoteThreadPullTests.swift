import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// What a client asks and holds while it polls a thread (`native.thread.delta.v1`). Nothing here opens a socket.
@Suite("Remote thread pulls")
struct RemoteThreadPullTests {
    typealias Channel = RemotePeerChannelTests.Channel
    static let agent = AgentID(rawValue: "thread")
    static let capabilities: Set<String> = [RemoteProtocol.nativeThreadCapability, RemoteProtocol.nativeThreadStartingCapability,
                                            RemoteProtocol.nativeThreadRevisionsCapability, RemoteProtocol.nativeThreadDeltaCapability]

    static func page(_ revision: UInt64) -> NativeThreadSnapshot {
        // "retry" is an action this host's capabilities don't back, so the client takes it off what it returns.
        NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: revision, running: true, supportedActions: ["send", "retry"],
                             dialogsSupported: true, dialogs: [],
                             messages: (1...5).map { NativeThreadMessage(entryID: "\($0)", role: "user", blocks: [.init(kind: .text, text: String(repeating: "h", count: 500))]) },
                             provisional: [NativeThreadMessage(entryID: "live", role: "assistant",
                                                               blocks: [.init(kind: .text, text: String(repeating: "word ", count: Int(revision)))])],
                             clipped: false)
    }

    static func shown(_ revision: UInt64) -> NativeThreadResult {
        var page = page(revision)
        page.supportedActions = ["send"]
        return .snapshot(value: page)
    }

    /// A client and the requests it sends.
    final class Link {
        let channel = Channel()
        let client: RemoteHostClient
        var calls: AsyncStream<(Int, RemoteRequest)>.Iterator

        init(_ capabilities: Set<String> = RemoteThreadPullTests.capabilities) {
            client = RemoteHostClient(peerChannel: channel, hostID: UUID(), capabilities: capabilities)
            calls = channel.calls.makeAsyncIterator()
        }

        func ask(_ request: NativeThreadRequest) -> Task<NativeThreadResult, Error> {
            let client = client
            return Task { try await client.nativeThread(agentID: RemoteThreadPullTests.agent, request: request) }
        }

        func poll(_ revision: UInt64) -> Task<NativeThreadResult, Error> { ask(.snapshot(expectedSessionID: "s", afterRevision: revision)) }

        /// The next request, which must be a pull.
        func pull() async throws -> (id: Int, pull: NativeThreadPull) {
            let (id, request) = try #require(await calls.next())
            guard case .nativeThreadPull(id, RemoteThreadPullTests.agent, let pull) = request else {
                Issue.record("sent \(request)")
                throw CancellationError()
            }
            return (id, pull)
        }

        func answer(_ id: Int, whole revision: UInt64) {
            client.receivePeerAnswer(id: id, reply: .nativeThread(id: id, result: .snapshot(value: RemoteThreadPullTests.page(revision))))
        }

        func answer(_ id: Int, from held: UInt64, to revision: UInt64) throws {
            let delta = try #require(NativeThreadDelta(from: RemoteThreadPullTests.page(held), to: RemoteThreadPullTests.page(revision)))
            client.receivePeerAnswer(id: id, reply: .nativeThreadDelta(id: id, delta: delta))
        }

        /// The poll that follows revision `revision`, answered whole.
        @discardableResult
        func hold(_ revision: UInt64) async throws -> Int {
            let poll = poll(revision - 1)
            let (id, _) = try await pull()
            answer(id, whole: revision)
            #expect(try await poll.value == RemoteThreadPullTests.shown(revision))
            return id
        }
    }

    @Test func eachPollNamesThePageHeldAndReturnsAWholeOne() async throws {
        let link = Link()
        let first = link.poll(1)
        var asked = try await link.pull()
        #expect(asked.pull == NativeThreadPull(piSessionID: "s", revision: 1), "nothing is held yet")
        link.answer(asked.id, whole: 2)
        #expect(try await first.value == Self.shown(2))

        // The page held keeps the action the client took off what it returned: the second delta says it is unchanged.
        for revision in UInt64(3)...5 {
            let held = asked.id
            let poll = link.poll(revision - 1)
            asked = try await link.pull()
            #expect(asked.pull == NativeThreadPull(piSessionID: "s", revision: revision - 1, held: held))
            try link.answer(asked.id, from: revision - 1, to: revision)
            #expect(try await poll.value == Self.shown(revision))
        }

        // Unchanged leaves the page where it is.
        let quiet = link.poll(5)
        let (id, _) = try await link.pull()
        let unchanged = NativeThreadResult.unchanged(piSessionID: "s", generation: "g", revision: 5)
        link.client.receivePeerAnswer(id: id, reply: .nativeThread(id: id, result: unchanged))
        #expect(try await quiet.value == unchanged)
        let next = link.poll(5)
        #expect(try await link.pull().pull.held == asked.id)
        next.cancel()
    }

    /// Home and search ask with a revision alone, a thread opens with nothing, and older history is a page of its own.
    @Test(arguments: [NativeThreadRequest.snapshot(), .snapshot(afterRevision: 2), .snapshot(expectedSessionID: "s"),
                      .snapshot(expectedSessionID: "s", beforeEntryID: "1", afterRevision: 2), .transcriptSnapshot()])
    func otherReadsAreSentAsTheyWere(_ request: NativeThreadRequest) async throws {
        let link = Link(Self.capabilities.union([RemoteProtocol.nativeThreadTranscriptCapability]))
        try await link.hold(2)
        let read = link.ask(request)
        let (id, sent) = try #require(await link.calls.next())
        #expect(sent == .nativeThread(id: id, agentID: Self.agent, request: request))
        read.cancel()
    }

    @Test func aHostThatDoesNotOfferItIsAskedAsBefore() async throws {
        let link = Link(Self.capabilities.subtracting([RemoteProtocol.nativeThreadDeltaCapability]))
        for revision in UInt64(2)...3 {
            let poll = link.poll(revision - 1)
            let (id, sent) = try #require(await link.calls.next())
            #expect(sent == .nativeThread(id: id, agentID: Self.agent, request: .snapshot(expectedSessionID: "s", afterRevision: revision - 1)))
            link.answer(id, whole: revision)
            #expect(try await poll.value == Self.shown(revision))
        }
    }

    /// Sent is not held: an answer nobody waited for is not what the next poll builds on.
    @Test func anAnswerDroppedWithItsPollIsNotHeld() async throws {
        let link = Link()
        let held = try await link.hold(2)
        let dropped = link.poll(2)
        let (late, _) = try await link.pull()
        dropped.cancel()
        _ = try? await dropped.value
        try link.answer(late, from: 2, to: 3)
        let poll = link.poll(2)
        let (id, pull) = try await link.pull()
        #expect(pull.held == held)
        link.answer(id, whole: 4)
        #expect(try await poll.value == Self.shown(4))
    }

    /// What the thread shows moved on without the page (it was read whole by a plain request): nothing is held for it.
    @Test func aPageOfAnotherRevisionIsNotNamed() async throws {
        let link = Link()
        try await link.hold(2)
        let poll = link.poll(7)
        #expect(try await link.pull().pull == NativeThreadPull(piSessionID: "s", revision: 7))
        poll.cancel()
    }

    @Test func aDeltaThatDoesNotFitIsAskedAgainWhole() async throws {
        let link = Link()
        try await link.hold(2)
        let poll = link.poll(2)
        let (id, _) = try await link.pull()
        var delta = try #require(NativeThreadDelta(from: Self.page(2), to: Self.page(3)))
        delta.messages = [.kept(from: 0, count: 99)]
        link.client.receivePeerAnswer(id: id, reply: .nativeThreadDelta(id: id, delta: delta))
        let again = try await link.pull()
        #expect(again.pull == NativeThreadPull(piSessionID: "s", revision: 2))
        link.answer(again.id, whole: 4)
        #expect(try await poll.value == Self.shown(4))
        let next = link.poll(4)
        #expect(try await link.pull().pull.held == again.id)
        next.cancel()
    }

    @Test func aFailureAndLeavingTheScreenLetThePageGo() async throws {
        let link = Link()
        try await link.hold(2)
        var poll = link.poll(2)
        let (id, _) = try await link.pull()
        let failure = NativeThreadResult.failure(code: "stale_session", message: "Refresh the thread before acting.")
        link.client.receivePeerAnswer(id: id, reply: .nativeThread(id: id, result: failure))
        #expect(try await poll.value == failure)
        poll = link.poll(2)
        #expect(try await link.pull().pull.held == nil)
        poll.cancel()

        for (watched, holds) in [([Self.agent], true), ([], false)] {
            let held = try await link.hold(3)
            let client = link.client
            let watching = Task { try await client.subscribeNativeThreads(watched) }
            let (id, _) = try #require(await link.calls.next())
            link.client.receivePeerAnswer(id: id, reply: .ok(id: id))
            try await watching.value
            poll = link.poll(3)
            #expect(try await link.pull().pull.held == (holds ? held : nil))
            poll.cancel()
        }
    }
}
