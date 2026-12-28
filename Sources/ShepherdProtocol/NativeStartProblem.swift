import Foundation
import ShepherdCore

/// The reviewed identity of a thread's held opening: the failed attempt's session and the first
/// message it never read, with the held set's revision. A Retry carries what its card reviewed;
/// the host sends held content only for an identity that still matches. `revision`, `operations`
/// and `imageCounts` are absent from older hosts, which cannot authorize a complete reviewed set.
public struct HeldOpening: Codable, Hashable, Sendable {
    public let sessionID: SessionID
    public let operationID: UUID
    public let revision: UUID?
    public let operations: [UUID]?
    public let imageCounts: [Int]?

    public init(sessionID: SessionID, operationID: UUID, revision: UUID? = nil,
                operations: [UUID]? = nil, imageCounts: [Int]? = nil) {
        self.sessionID = sessionID
        self.operationID = operationID
        self.revision = revision
        self.operations = operations
        self.imageCounts = imageCounts
    }
}

/// Why an agent's pi stopped, before it served its thread or on its own after: the host names the
/// cause from pi's exit and its last lines on stderr, keeps the agent, and says so in the
/// thread's snapshot (`NativeThreadSnapshot.startProblem`) until pi starts again.
public struct NativeStartProblem: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        /// pi found no model it can use ("No models available").
        case notSignedIn
        /// An extension failed to load, which ends pi in every mode.
        case extensionFailed
        /// The shell found no pi to run (exit 127 or 126).
        case engineMissing
        /// Shepherd's pi home and the user's own pi overlap, so Shepherd starts no pi there.
        case homeUnsafe
        /// pi didn't find the conversation it was resuming and would have started a new one under
        /// its id, so Shepherd stopped it before it wrote anything.
        case resumedAsNew
        /// The thread's folder is gone (moved, renamed or deleted), so Shepherd starts no pi.
        case folderMissing
        /// Anything else before it served: pi's own words say why.
        case exited
        /// pi stopped on its own after it served (a crash, a signal, or an exit Shepherd didn't
        /// ask for). The conversation is saved; Retry starts pi again.
        case stopped
        /// The thread's harness isn't installed, so the host started nothing and starts it once it is. `lines` is what the
        /// host says to do.
        case harnessMissing
        /// The host started nothing for another reason (a sign-in, a harness that can't run). `lines` is why.
        case refused

        /// A cause a newer host names reads as `exited`, whose lines still say why.
        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .exited
        }
    }

    /// The most lines of pi's stderr a problem carries.
    public static let maxLines = 6

    public var kind: Kind
    /// pi's exit code; nil when a signal ended it (Shepherd's stop included).
    public var exitCode: Int32?
    /// The signal that ended pi; nil when it exited with a code.
    public var signal: Int32?
    /// pi's last lines on stderr, oldest first, without colour codes or blank lines.
    public var lines: [String]
    /// A message sent to this stopped thread starts it again and goes to it; nil when only Retry starts it.
    public var resumesOnSend: Bool?

    /// What stopped a start, on which harness and model, for a client that says it in its own words. nil from an older host,
    /// and for a harness that served before it stopped: `kind` and `lines` then say it.
    public var cause: NativeStartCause?
    /// The thread's first message was never read, and the host holds it for Retry. nil when it holds none.
    public var holdsMessage: Bool?
    /// The reviewed identity of the held opening, for Retry to carry back. nil when the host
    /// holds none, or when an older host names only `holdsMessage`.
    public var heldOpening: HeldOpening?

    public init(kind: Kind, exitCode: Int32? = nil, signal: Int32? = nil, lines: [String] = [], resumesOnSend: Bool? = nil,
                cause: NativeStartCause? = nil, holdsMessage: Bool? = nil, heldOpening: HeldOpening? = nil) {
        self.cause = cause
        self.holdsMessage = holdsMessage
        self.heldOpening = heldOpening
        self.kind = kind
        self.exitCode = exitCode
        self.signal = signal
        self.lines = lines
        self.resumesOnSend = resumesOnSend
    }

    private enum CodingKeys: String, CodingKey { case kind, exitCode, signal, lines, resumesOnSend, cause, holdsMessage, heldOpening }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .exited
        exitCode = try? c.decodeIfPresent(Int32.self, forKey: .exitCode)
        signal = try? c.decodeIfPresent(Int32.self, forKey: .signal)
        lines = (try? c.decodeIfPresent([String].self, forKey: .lines)) ?? []
        resumesOnSend = try? c.decodeIfPresent(Bool.self, forKey: .resumesOnSend)
        // A reason a newer host names leaves `kind` and `lines` to say it.
        cause = try? c.decodeIfPresent(NativeStartCause.self, forKey: .cause)
        holdsMessage = try? c.decodeIfPresent(Bool.self, forKey: .holdsMessage)
        heldOpening = try? c.decodeIfPresent(HeldOpening.self, forKey: .heldOpening)
    }
}

/// What stopped a thread's start, as facts a client words itself (`NativeStartProblem.cause`).
public struct NativeStartCause: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, Hashable, Sendable, CaseIterable {
        /// It wasn't ready in time, so Shepherd stopped it.
        case timedOut
        /// It ended before it was ready.
        case exited
        case signedOut
        /// Switched off in Settings.
        case off
        case notInstalled
        /// It no longer offers the thread's model.
        case modelGone
        /// Its models couldn't be read, so nothing says the thread's can run.
        case unreadable
        /// The person stopped it while it was starting.
        case stoppedByPerson
    }

    public var reason: Reason
    /// `AgentEngine.rawValue`.
    public var harness: String
    /// "provider/id", as the harness names it.
    public var model: String?

    public init(reason: Reason, harness: String, model: String? = nil) {
        self.reason = reason
        self.harness = harness
        self.model = model
    }
}
