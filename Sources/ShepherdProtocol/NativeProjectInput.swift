import Foundation

/// A user message a Project's owner delivered to its coordinator, not words the person typed: a worker event (a host event such as
/// a restart interrupt is one), a reminder coming due, or the person's answer on a decision card. The owner marks it on the
/// message itself as pi saves it (`shepherdInput` in the coordinator's session), so a client tells it from the person's own
/// messages however old the session is, with no list of delivery IDs to outgrow. The coordinator reads the message's text unchanged.
public struct NativeProjectInput: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A worker event the owner relayed (`ProjectMessage.source`).
        case event
        /// The coordinator's own reminder coming due (`ProjectMessage.reminder`).
        case reminder
        /// The person's answer on a decision card (`ProjectMessage.decisionID`): drawn as a compact line, never hidden.
        case decision
    }

    public var kind: Kind
    /// `decision`: the card it answers, its question, and the option chosen or the person's own words (exactly one).
    public var decisionID: UUID?
    public var question: String?
    public var option: String?
    public var words: String?

    public init(kind: Kind, decisionID: UUID? = nil, question: String? = nil, option: String? = nil, words: String? = nil) {
        self.kind = kind; self.decisionID = decisionID; self.question = question; self.option = option; self.words = words
    }

    /// A wake-up the coordinator acts on, which no Project conversation draws.
    public var isWakeup: Bool { kind != .decision }
}
