import Foundation
import ShepherdCore
import ShepherdProtocol

/// One way a state broadcast is encoded for remote clients (`SessionServer.remoteState`).
struct RemoteStateView: Hashable {
    var designs: Bool
    var legacy: Bool
    var whole: Bool
    /// Project summaries instead of full records (a client that listed `logicalProjects.summaries.v1`).
    var summaries: Bool
    var includeIcons: Bool
    /// Without thumbnails, for a workspace that fits its reader's frame only so.
    var plain = false
    var creationCaller: String?
}

/// A workspace as a client was sent it: already without anything that client may not see, so what is measured from it
/// can't hold more than that client's whole workspace would. Clients sent the same one share it, and so the next diff.
final class RemoteStateSnapshot {
    let state: ShepherdState
    /// About how large it is sent whole: measured, or as the last one that was measured.
    fileprivate(set) var wholeBytes: Int

    init(_ state: ShepherdState, wholeBytes: Int = 0) {
        self.state = state
        self.wholeBytes = wholeBytes
    }
}

/// The workspace a client holds once a frame has reached it.
struct RemoteStateHeld {
    let snapshot: RemoteStateSnapshot
    /// How many deltas it is past a whole workspace (`RemoteReply.stateDelta`).
    let sequence: Int
}

/// The frames of one broadcast. Each view is encoded whole at most once, and only for a client that needs it; each
/// workspace clients still hold is diffed once, however many clients hold it.
struct RemoteStateFrames {
    private struct Step: Hashable { var view: RemoteStateView, from: ObjectIdentifier }
    private struct Delta {
        let value: ShepherdStateDelta
        /// Keeps the workspace it was made from alive, and so its identity unique.
        let from: RemoteStateSnapshot
        /// By the sequence each was sent with.
        var payloads: [Int: Data?] = [:]
    }

    private var snapshots: [RemoteStateView: RemoteStateSnapshot] = [:]
    private var wholes: [RemoteStateView: Data?] = [:]
    private var deltas: [Step: Delta] = [:]
    private(set) var wholeEncodes = 0
    var diffs: Int { deltas.count }

    /// The frame that brings a client to `state`, which is `view` of the workspace: what changed since `held`, or all of
    /// it when the client holds nothing a delta can start from, or the delta would not be clearly smaller. A workspace
    /// too large for one frame still goes out as a delta. Nil when neither fits in `limit` bytes.
    mutating func frame(of state: @autoclosure () -> ShepherdState, as view: RemoteStateView, after held: RemoteStateHeld?,
                        limit: Int) -> (payload: Data, holds: RemoteStateHeld)? {
        let snapshot = snapshots[view] ?? RemoteStateSnapshot(state())
        snapshots[view] = snapshot
        func fits(_ payload: Data?) -> Data? { payload.flatMap { $0.count - 1 <= limit ? $0 : nil } }

        var delta: (payload: Data, holds: RemoteStateHeld)?
        if let held, let payload = fits(deltaPayload(to: snapshot, as: view, after: held)) {
            delta = (payload, RemoteStateHeld(snapshot: snapshot, sequence: held.sequence + 1))
            if payload.count * 2 <= held.snapshot.wholeBytes {
                if snapshot.wholeBytes == 0 { snapshot.wholeBytes = held.snapshot.wholeBytes }
                return delta
            }
        }
        if let whole = fits(wholePayload(of: snapshot, as: view)) {
            return (whole, RemoteStateHeld(snapshot: snapshot, sequence: 0))
        }
        return delta
    }

    /// The size of the largest view encoded whole, for the log.
    var largestWhole: Int { wholes.values.compactMap { $0?.count }.max() ?? 0 }

    private mutating func wholePayload(of snapshot: RemoteStateSnapshot, as view: RemoteStateView) -> Data? {
        if let known = wholes[view] { return known }
        wholeEncodes += 1
        let payload = try? NDJSON.encode(RemoteReply.stateChanged(state: snapshot.state))
        wholes[view] = .some(payload)
        if let payload { snapshot.wholeBytes = payload.count }
        return payload
    }

    private mutating func deltaPayload(to snapshot: RemoteStateSnapshot, as view: RemoteStateView, after held: RemoteStateHeld) -> Data? {
        let step = Step(view: view, from: ObjectIdentifier(held.snapshot))
        var delta = deltas[step] ?? Delta(value: ShepherdStateDelta(from: held.snapshot.state, to: snapshot.state), from: held.snapshot)
        if let known = delta.payloads[held.sequence] { return known }
        let payload = try? NDJSON.encode(RemoteReply.stateDelta(base: held.sequence, sequence: held.sequence + 1, delta: delta.value))
        delta.payloads[held.sequence] = .some(payload)
        deltas[step] = delta
        return payload
    }
}
