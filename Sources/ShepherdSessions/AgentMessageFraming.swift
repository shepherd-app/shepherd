import Foundation
import ShepherdProtocol

/// What a thread reads when another agent messages or steers it (`agent_send`, `agent_steer`):
/// the text arrives as a user message, so the first words say it is an agent's and not the
/// user's, and that a reply is for when it asks for one. The panes extension's prompt rules say
/// the same once for the whole session.
public enum AgentMessageFraming {
    /// The longest sender name the header carries.
    static let nameLimit = 80

    /// `text` under the header naming `sender`.
    public static func framed(from sender: String, _ text: String) -> String {
        "[from: \(label(sender)), an agent, not the user. Reply with agent_send only if this asks for a reply.] \(text)"
    }

    /// `text` under the header naming `sender`, with the trusted record the host carries
    /// beside the delivery (`senderID` when the sender's thread is known). The one place that
    /// binds the two, so the record and the words cannot disagree.
    public static func framedMessage(from sender: String, senderID: String? = nil, _ text: String)
        -> (text: String, agent: NativeAgentMessage) {
        (framed(from: sender, text), NativeAgentMessage(senderID: senderID, senderName: sender, body: text))
    }

    /// A name as one short line that cannot close the header early: an agent's name comes from
    /// its first prompt, so it may hold line breaks and brackets.
    static func label(_ name: String) -> String {
        let flat = name.unicodeScalars.map { $0 == "[" || $0 == "]" ? " " : ($0.properties.isWhitespace ? " " : Character($0)) }
        let words = String(flat).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !words.isEmpty else { return "an agent" }
        return words.count <= nameLimit ? words : String(words.prefix(nameLimit - 1)) + "…"
    }
}

extension NativeAgentMessage {
    /// Whether `text` is exactly this message under the host's framing: the whole prompt, so a
    /// pasted copy of the same words elsewhere never matches by text alone. Never parses a
    /// prefix out of prose; the record comes only from the delivery that carried it.
    func proves(_ text: String) -> Bool {
        text == AgentMessageFraming.framed(from: senderName, body)
    }
}
