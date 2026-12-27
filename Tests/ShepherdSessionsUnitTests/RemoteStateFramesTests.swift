import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Which frame each client of a broadcast is sent, and how much work the broadcast is. Counts, never timings.
@Suite("Remote state frames")
struct RemoteStateFramesTests {
    private static let view = RemoteStateView(designs: false, legacy: false, whole: false, summaries: false, includeIcons: false)
    private static let cap = NDJSON.maxPayloadBytes

    private func workspace(_ count: Int, nameBytes: Int = 20) -> ShepherdState {
        let space = Space(name: "acme", path: "/tmp/acme")
        let tabs = (0..<count).map { ShepherdCore.Tab(spaceID: space.id, order: $0, layout: .leaf(LeafPane(cwd: space.path))) }
        return ShepherdState(spaces: [space], tabs: tabs,
                             agents: tabs.map { Agent(name: String(repeating: "n", count: nameBytes), spaceID: space.id, tabID: $0.id) })
    }

    private func held(_ state: ShepherdState, sequence: Int = 0) throws -> RemoteStateHeld {
        RemoteStateHeld(snapshot: RemoteStateSnapshot(state, wholeBytes: try NDJSON.encode(RemoteReply.stateChanged(state: state)).count),
                        sequence: sequence)
    }

    private func read(_ payload: Data?) throws -> RemoteReply { try NDJSON.decode(RemoteReply.self, from: try #require(payload).dropLast()) }

    @Test func clientsHoldingOneWorkspaceShareOneDiffAndNoneIsEncodedWhole() throws {
        let old = workspace(100)
        var new = old
        new.agents[3].status = .working
        let first = try held(old), later = RemoteStateHeld(snapshot: first.snapshot, sequence: 4)
        var frames = RemoteStateFrames(), sent: [(payload: Data, holds: RemoteStateHeld)] = []
        for client in [first, first, later, first] {
            let frame = frames.frame(of: new, as: Self.view, after: client, limit: Self.cap)
            sent.append(try #require(frame))
        }
        #expect(frames.diffs == 1 && frames.wholeEncodes == 0)
        #expect(sent.map(\.holds.sequence) == [1, 1, 5, 1])
        #expect(Set(sent.map { ObjectIdentifier($0.holds.snapshot) }).count == 1, "the next broadcast diffs once too")
        guard case .stateDelta(4, 5, let delta) = try read(sent[2].payload) else { Issue.record("expected a delta"); return }
        #expect(try delta.applied(to: old) == new)
        #expect(sent[0].payload.count < 1_000)
    }

    @Test func aClientThatHoldsNothingIsSentTheWholeWorkspaceAsBefore() throws {
        let state = workspace(10)
        var frames = RemoteStateFrames()
        for _ in 0..<3 {
            let frame = frames.frame(of: state, as: Self.view, after: nil, limit: Self.cap)
            let sent = try #require(frame)
            #expect(sent.payload == (try NDJSON.encode(RemoteReply.stateChanged(state: state))))
            #expect(sent.holds.sequence == 0)
        }
        #expect(frames.wholeEncodes == 1 && frames.diffs == 0)
    }

    @Test func aDeltaThatIsNotClearlySmallerIsTheWholeWorkspace() throws {
        let old = workspace(20)
        var new = old
        for index in new.agents.indices { new.agents[index].status = .working }
        var frames = RemoteStateFrames()
        let frame = try frames.frame(of: new, as: Self.view, after: held(old, sequence: 7), limit: Self.cap)
        let sent = try #require(frame)
        #expect(try read(sent.payload) == .stateChanged(state: new))
        #expect(sent.holds.sequence == 0)
    }

    /// Over the cap a client that reads deltas goes on, however large the change; an older one keeps its last state.
    @Test func aWorkspaceOverTheFrameCapStillGoesOutAsADelta() throws {
        let old = workspace(12, nameBytes: 90_000)
        var new = old
        for index in 0..<8 { new.agents[index].status = .working }
        #expect(try NDJSON.encode(RemoteReply.stateChanged(state: new)).count > Self.cap)
        var frames = RemoteStateFrames()
        let older = frames.frame(of: new, as: Self.view, after: nil, limit: Self.cap)
        #expect(older == nil)
        let frame = try frames.frame(of: new, as: Self.view, after: held(old), limit: Self.cap)
        let sent = try #require(frame)
        guard case .stateDelta(0, 1, let delta) = try read(sent.payload) else { Issue.record("expected a delta"); return }
        #expect(try delta.applied(to: old) == new)
        #expect(frames.wholeEncodes == 1)
    }
}
