import Foundation

/// A decision the coordinator asks the person on a card (`project_ask_decision`): one question, a few options with their
/// tradeoffs, optionally the one it recommends. Only the person answers it, on the card; the answer reaches the coordinator as the
/// person's own message (`ProjectMessage.decisionID`). The coordinator closes one that no longer applies (`project_close_decision`),
/// and a closed decision refuses a late answer.
public struct ProjectDecision: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable { case open, answered, closed }
    public enum Closure: String, Codable, Sendable { case superseded, withdrawn }
    public struct Option: Codable, Hashable, Sendable {
        public var label: String
        /// One line: what choosing it costs or buys.
        public var tradeoff: String?
        public init(label: String, tradeoff: String? = nil) { self.label = label; self.tradeoff = tradeoff }
    }

    public static let maximumQuestionBytes = 2_000
    public static let maximumLabelLength = 120
    public static let maximumTradeoffLength = 300
    public static let maximumNoteLength = 300
    public static let maximumAnswerLength = 4_000
    public static let optionCount = 2...5
    /// The working set: a new decision retires the oldest answered or closed ones past this; open ones are never retired.
    public static let maximumCount = 32

    /// The asking operation's identity.
    public var id: UUID
    public var question: String
    public var options: [Option]
    /// The label of the option the coordinator recommends.
    public var recommended: String?
    /// The card also takes the person's own words.
    public var allowsText: Bool?
    public var phase: Phase
    /// The option the person chose, or nil when they answered in their own words (`answerText`).
    public var chosenOption: String?
    public var answerText: String?
    /// The person's message that carried the answer to the coordinator.
    public var answerMessageID: UUID?
    public var closure: Closure?
    public var closeNote: String?
    public var closeOperationID: UUID?
    /// The person's newest message when it closed: its card stays, saying why, until they send another.
    public var closedAfter: UUID?
    public var revision: UInt64

    public init(id: UUID, question: String, options: [Option], recommended: String? = nil, allowsText: Bool? = nil,
                phase: Phase = .open, revision: UInt64 = 1) {
        self.id = id; self.question = question; self.options = options; self.recommended = recommended
        self.allowsText = allowsText; self.phase = phase; self.revision = revision
    }

    public func validate() throws {
        func require(_ valid: Bool, _ message: String) throws { if !valid { throw ProjectValidationError(message) } }
        let labels = options.map(\.label)
        try require(!question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.utf8.count <= Self.maximumQuestionBytes,
                    "A decision needs a question up to 2000 UTF-8 bytes.")
        try require(Self.optionCount.contains(options.count) && Set(labels).count == labels.count
                    && options.allSatisfy { !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.label.contains("\n")
                        && $0.label.count <= Self.maximumLabelLength
                        && ($0.tradeoff.map { !$0.contains("\n") && $0.count <= Self.maximumTradeoffLength } ?? true) },
                    "A decision needs 2–5 distinct one-line options (label ≤120 characters, tradeoff ≤300).")
        try require(recommended.map(labels.contains) ?? true, "The recommended option must be one of the option labels.")
        try require((closeNote?.count ?? 0) <= Self.maximumNoteLength && (answerText?.count ?? 0) <= Self.maximumAnswerLength
                    && (chosenOption.map(labels.contains) ?? true) && revision > 0, "Invalid decision state.")
    }
}
