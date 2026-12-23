import Foundation
import ShepherdCore
import ShepherdUI
import ShepherdRemote

// The Activity sidebar's Pinned section (Sidebar › Pinned): which threads the user pinned, as
// view state of this Mac. Plain values, so the order, persistence and pruning are testable
// without a view model.

/// A thread the Activity sidebar can pin: one of This Mac's agents, or one on a configured host
/// (its host's id is the configuration's, which survives launches).
public enum PinnedThread: Hashable, Sendable {
    case local(AgentID)
    case remote(RemoteAgentRef)

    /// The thread a sidebar row opens; nil for a design, which is never pinned.
    public init?(_ row: SidebarRowID) {
        switch row {
        case .local(let id): self = .local(id)
        case .remote(let ref): self = .remote(ref)
        case .design, .remoteDesign, .dispatch: return nil
        }
    }

    public var row: SidebarRowID {
        switch self {
        case .local(let id): .local(id)
        case .remote(let ref): .remote(ref)
        }
    }

    public var agentID: AgentID {
        switch self {
        case .local(let id): id
        case .remote(let ref): ref.agentID
        }
    }

    /// What a pin is kept under: "local:<agent>", or "<host>:<agent>" for a host's thread.
    public var key: String {
        switch self {
        case .local(let id): "local:\(id.rawValue)"
        case .remote(let ref): "\(ref.hostID.uuidString):\(ref.agentID.rawValue)"
        }
    }

    public init?(key: String) {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let head = key[..<colon]
        let agent = String(key[key.index(after: colon)...])
        guard !agent.isEmpty else { return nil }
        if head == "local" {
            self = .local(AgentID(rawValue: agent))
        } else if let host = UUID(uuidString: String(head)) {
            self = .remote(RemoteAgentRef(hostID: host, agentID: AgentID(rawValue: agent)))
        } else {
            return nil
        }
    }
}

/// The pinned threads, oldest pin first: the order the Pinned section lists them in.
public struct SidebarPins: Equatable {
    public private(set) var threads: [PinnedThread] = []
    /// Pins `prune` let go of, kept for this launch: a moving thread can leave its old Mac before the new one lists it.
    private var dropped: [Dropped] = []
    private struct Dropped: Equatable {
        let thread: PinnedThread
        let index: Int
    }

    public init(_ threads: [PinnedThread] = []) {
        var seen = Set<PinnedThread>()
        self.threads = threads.filter { seen.insert($0).inserted }
    }

    /// The pins as stored; a key nothing reads (from another version) is dropped.
    public init(keys: [String]) {
        self.init(keys.compactMap(PinnedThread.init(key:)))
    }

    public var keys: [String] { threads.map(\.key) }
    public var isEmpty: Bool { threads.isEmpty }
    /// A pin let go of may still come back, so there is something to prune for even with no pins.
    public var isAwaitingMoves: Bool { !dropped.isEmpty }

    public func contains(_ thread: PinnedThread) -> Bool { threads.contains(thread) }

    /// Pins a thread after the others; false when it already was.
    @discardableResult public mutating func pin(_ thread: PinnedThread) -> Bool {
        guard !contains(thread) else { return false }
        dropped.removeAll { $0.thread.agentID == thread.agentID }
        threads.append(thread)
        return true
    }

    @discardableResult public mutating func unpin(_ thread: PinnedThread) -> Bool {
        guard let index = threads.firstIndex(of: thread) else { return false }
        threads.remove(at: index)
        return true
    }

    /// Pins a thread that isn't, unpins one that is; true when it is pinned now.
    @discardableResult public mutating func toggle(_ thread: PinnedThread) -> Bool {
        if unpin(thread) { return false }
        pin(thread)
        return true
    }

    /// Drops the pins of threads that are gone; true when the pins changed. A thread of This Mac's is gone
    /// when it is not in `localAgents`; a host's when the host is no longer configured, or when
    /// it has sent its threads (`hostAgents`: every host that has, this launch) and this is not
    /// among them. A host that has sent nothing yet keeps its pins, so a launch before it connects
    /// forgets none. `moved` is where each thread that arrived from another Mac is listed now: its
    /// pin follows it there, at its old place, even when it arrives after the old Mac dropped it. A
    /// thread listed again where it was pinned (a move undone) takes its pin back.
    @discardableResult public mutating func prune(localAgents: Set<AgentID>, configuredHosts: Set<UUID>,
                                           hostAgents: [UUID: Set<AgentID>], moved: [AgentID: PinnedThread] = [:]) -> Bool {
        let before = threads
        var kept: [PinnedThread] = []
        for (index, thread) in threads.enumerated() {
            let gone = switch thread {
            case .local(let id): !localAgents.contains(id)
            case .remote(let ref):
                !configuredHosts.contains(ref.hostID) || hostAgents[ref.hostID].map { !$0.contains(ref.agentID) } ?? false
            }
            if gone { dropped.append(Dropped(thread: thread, index: index)) } else { kept.append(thread) }
        }
        for entry in dropped {
            let isBack = switch entry.thread {
            case .local(let id): localAgents.contains(id)
            case .remote(let ref): hostAgents[ref.hostID]?.contains(ref.agentID) == true
            }
            guard let now = isBack ? entry.thread : moved[entry.thread.agentID] else { continue }
            if !kept.contains(now) { kept.insert(now, at: min(entry.index, kept.count)) }
            dropped.removeAll { $0 == entry }
        }
        threads = kept
        return threads != before
    }
}

extension SidebarPins {
    /// Per-Mac view state beside the sidebar's other choices (`shepherd.sidebar.collapsedProjects`):
    /// not in state.json, never sent to another device, and not reset by Reset settings.
    public static let defaultsKey = "shepherd.sidebar.pinned"

    public init(defaults: UserDefaults) {
        self.init(keys: defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(keys, forKey: Self.defaultsKey)
    }
}

/// The words and glyphs of pinning, in every place that offers it.
public enum PinWords {
    /// The row menu's and the thread options menu's item.
    public static func menuTitle(pinned: Bool) -> String { pinned ? "Unpin" : "Pin" }
    public static func symbol(pinned: Bool) -> String { pinned ? "pin.slash" : SHGlyph.pin.symbolName }
    /// The palette's command, named for what it does now.
    public static func paletteTitle(pinned: Bool) -> String { pinned ? "Unpin thread" : "Pin thread" }
}

