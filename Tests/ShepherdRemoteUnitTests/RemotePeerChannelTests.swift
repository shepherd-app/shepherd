import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// A client of a Mac that opened a connection to this host (`fleet.link.v1`): its requests leave as calls, an answer by id resumes
/// them, and a connection that closes fails what waits. Nothing here opens a socket.
@Suite("Remote host client over a peer's connection")
struct RemotePeerChannelTests {
    /// The connection the calls go out on: it remembers them in order and what it was told to close.
    final class Channel: RemoteHostClientPeerChannel, @unchecked Sendable {
        let calls: AsyncStream<(Int, RemoteRequest)>
        private let continuation: AsyncStream<(Int, RemoteRequest)>.Continuation
        private let lock = NSLock()
        private var closing: [String] = []
        var accepts = true

        init() { (calls, continuation) = AsyncStream.makeStream() }

        func send(callID: Int, request: RemoteRequest) -> Bool {
            guard accepts else { return false }
            continuation.yield((callID, request))
            return true
        }

        func close(reason: String) { lock.lock(); closing.append(reason); lock.unlock() }
        var closed: [String] { lock.lock(); defer { lock.unlock() }; return closing }
    }

    static let mini = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    static let capabilities: Set<String> = [RemoteProtocol.fleetLinkCapability, RemoteProtocol.fleetPressureCapability]

    static func sample() -> FleetPressureSample {
        FleetPressureSample(cpuUtilization: 0.2, cpuCount: 8, totalMemoryBytes: 1 << 34, availableMemoryBytes: 1 << 33, activeAgents: 1)
    }

    @Test func viewerCancellationBeforeAndAfterTransmission() async throws {
        let channel = Channel()
        let query = WorkerRequest(lead: AgentID(), work: 1, dispatchID: UUID(), worker: AgentID(),
                                  action: .answer(address: .init(work: 1, questionID: UUID(), attempt: UUID()), option: 0))
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini,
                                      capabilities: [RemoteProtocol.orchestratorsCapability, RemoteProtocol.workerViewCapability])
        // A transport attempt here would throw not_sent instead of CancellationError.
        channel.accepts = false
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.workerView(query)
        }
        do { _ = try await cancelled.value; Issue.record("Sent pre-cancelled answer") }
        catch is CancellationError {}

        // Cancel on the client queue while the viewer frame is being constructed,
        // before transmit, without sleeps or a timing race.
        let (stream, start) = AsyncStream<@Sendable () -> Void>.makeStream()
        let queued = Task {
            var iterator = stream.makeAsyncIterator()
            let cancel = try #require(await iterator.next())
            return try await client.request(workerAnswer: true) { id in
                cancel()
                return .orchestrators(id: id, request: .worker(query))
            }
        }
        start.yield { queued.cancel() }
        do { _ = try await queued.value; Issue.record("Sent cancelled queued answer") }
        catch is CancellationError {}

        channel.accepts = true
        let sent = Task { try await client.workerView(query) }
        var calls = channel.calls.makeAsyncIterator()
        let (id, _) = try #require(await calls.next())
        sent.cancel()
        do { _ = try await sent.value; Issue.record("Cancelled answer reported success") }
        catch RemoteHostClientError.outcomeUnknown {}
        client.receivePeerAnswer(id: id, reply: .workerView(id: id, view: .init(dispatchID: query.dispatchID, accepted: true)))
        await client.waitUntilIdle()
        #expect(channel.closed.isEmpty)
    }

    @Test(arguments: ["refused", "lost", "malformed", "unknown"])
    func workerAnswerAcknowledgement(_ outcome: String) async throws {
        let channel = Channel()
        let query = WorkerRequest(lead: AgentID(), work: 1, dispatchID: UUID(), worker: AgentID(),
                                  action: .answer(address: .init(work: 1, questionID: UUID(), attempt: UUID()), option: 1))
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini,
                                      capabilities: [RemoteProtocol.orchestratorsCapability, RemoteProtocol.workerViewCapability])
        channel.accepts = false
        do {
            _ = try await client.orchestrators(.worker(query))
            Issue.record("Generic endpoint allowed a worker call")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "unsupported") }
        do {
            _ = try await client.workerView(query)
            Issue.record("Unsent request succeeded")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "not_sent") }
        channel.accepts = true
        let pending = Task { try await client.workerView(query) }
        var calls = channel.calls.makeAsyncIterator()
        let (id, _) = try #require(await calls.next())
        switch outcome {
        case "lost": client.peerChannelClosed(reason: "disconnect")
        case "malformed": client.receivePeerAnswer(id: id, reply: .ok(id: id))
        default:
            let code = outcome == "unknown" ? "outcome_unknown" : "forbidden"
            client.receivePeerAnswer(id: id, reply: .error(id: id, code: code, message: "clientSecret=synthetic"))
        }
        do {
            _ = try await pending.value
            Issue.record("Expected no acknowledgement")
        } catch RemoteHostClientError.outcomeUnknown(let message) {
            #expect(outcome != "refused" && !message.contains("synthetic"))
        } catch RemoteHostClientError.rejected(_, let message) {
            #expect(outcome == "refused" && !message.contains("synthetic"))
        }
    }

    @Test func aClientKnowsWhatTheMacItIsForOffers() {
        let client = RemoteHostClient(peerChannel: Channel(), hostID: Self.mini, capabilities: Self.capabilities)
        #expect(client.hostID == Self.mini && client.capabilities == Self.capabilities)
    }

    @Test func aRequestLeavesAsACallAndTheAnswerWithItsIdResumesIt() async throws {
        let channel = Channel()
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini, capabilities: Self.capabilities)
        let asked = Task { try await client.fleetPressureNow() }
        var calls = channel.calls.makeAsyncIterator()
        let (id, request) = try #require(await calls.next())
        guard case .fleetPressureNow(let inner) = request else { Issue.record("sent \(request)"); return }
        #expect(inner == id, "the call and the request inside it carry one id")

        client.receivePeerAnswer(id: id, reply: .fleetPressureSample(id: id, sample: Self.sample(), readiness: nil))
        let answer = try await asked.value
        #expect(answer.sample == Self.sample())
        // Nothing is in flight now.
        await client.waitUntilIdle()
    }

    @Test func eachCallHasItsOwnIdAndAnAnswerGoesToTheRequestItNames() async throws {
        let channel = Channel()
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini, capabilities: Self.capabilities)
        let pressure = Task { try await client.fleetPressureNow() }
        let sync = Task { try await client.fleetSyncState(.hello(vector: FleetVersionVector([:]))) }
        var calls = channel.calls.makeAsyncIterator()
        var ids: [String: Int] = [:]
        for _ in 0..<2 {
            let (id, request) = try #require(await calls.next())
            switch request {
            case .fleetPressureNow: ids["pressure"] = id
            case .fleetSync: ids["sync"] = id
            default: Issue.record("sent \(request)")
            }
        }
        let (pressureID, syncID) = (try #require(ids["pressure"]), try #require(ids["sync"]))
        #expect(pressureID != syncID)
        // Answered in the other order: each answer reaches the request whose id it carries (a mix-up would be an unexpected reply).
        client.receivePeerAnswer(id: syncID, reply: .fleetSyncReply(id: syncID, reply: .state(vector: FleetVersionVector([:]))))
        client.receivePeerAnswer(id: pressureID, reply: .fleetPressureSample(id: pressureID, sample: Self.sample(), readiness: nil))
        let (answered, vector) = (try await pressure.value, try await sync.value)
        #expect(answered.sample == Self.sample() && vector == FleetVersionVector([:]))
        // And one for no request is dropped, not taken for another's.
        client.receivePeerAnswer(id: 9_999, reply: .ok(id: 9_999))
        await client.waitUntilIdle()
    }

    @Test func aConnectionThatClosesFailsEveryRequestWaitingAndRefusesTheNext() async throws {
        let channel = Channel()
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini, capabilities: Self.capabilities)
        let waiting = Task { try await client.fleetPressureNow() }
        var calls = channel.calls.makeAsyncIterator()
        _ = await calls.next()
        client.peerChannelClosed(reason: "the connection closed")
        do { _ = try await waiting.value; Issue.record("answered after the connection closed") }
        catch RemoteHostClientError.disconnected {}
        await client.waitUntilIdle()
        do { _ = try await client.fleetPressureNow(); Issue.record("sent on a closed connection") }
        catch RemoteHostClientError.rejected(let code, _) { #expect(code == "not_sent") }
    }

    @Test func aCallTheConnectionCannotTakeIsNotSentAndTheClientSaysSo() async throws {
        let channel = Channel()
        channel.accepts = false
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini, capabilities: Self.capabilities)
        do { _ = try await client.fleetPressureNow(); Issue.record("sent") }
        catch RemoteHostClientError.rejected(let code, _) { #expect(code == "not_sent") }
        #expect(channel.closed.isEmpty, "a call that wasn't sent doesn't end the connection")
    }

    @Test func closingTheClientClosesTheConnectionItSendsOverOnce() async throws {
        let channel = Channel()
        let client = RemoteHostClient(peerChannel: channel, hostID: Self.mini, capabilities: Self.capabilities)
        client.disconnect()
        client.disconnect()
        await client.waitUntilIdle()
        #expect(channel.closed == ["closed"])
    }
}
