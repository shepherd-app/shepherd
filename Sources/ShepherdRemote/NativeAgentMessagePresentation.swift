import Foundation
import Observation
import ShepherdProtocol

// How a client draws messages other agents sent (`agent_send`, `agent_steer`, a Fleet
// message or result): as those agents' own compact cards (AgentOriginCard), grouped when
// adjacent, never as the person's message and never with the person's edit/retry actions.
// Only the host's structured fields say a message is one; its words are never matched, so a
// paste of a framed message stays the person's.

/// What kind of agent message a card row is: a note read at a turn boundary, a steer read
/// mid-turn, or one whose thread closed before its summary arrived. Verified host metadata,
/// never read from the words.
public enum NativeAgentMessageKind: Equatable, Hashable, Sendable {
    case note
    case steer
    case gone
}

/// What an agent-message card draws: the presentation model over the host's
/// `ShepherdProtocol.NativeAgentMessage`. The boundary maps `isSteer == true` to `.steer`
/// and anything else to `.note`; `.gone` is set only from the explicit verified
/// closed-before-summary event once the host defines it, never from a missing sender or an
/// unresolvable thread. A missing sender only suppresses Open thread; the delivered body
/// always shows.
public struct NativeAgentMessageContent: Equatable, Hashable, Sendable {
    /// The sender's thread, when it is one this client could open.
    public var senderID: String?
    public var senderName: String
    /// The sender's original words, untrusted prose.
    public var body: String
    public var kind: NativeAgentMessageKind
    /// The sender's short reference as the host knows it ("W525"), shown ahead of the name. Nil
    /// for a sender with none.
    public var reference: String?

    public init(senderID: String?, senderName: String, body: String, kind: NativeAgentMessageKind = .note, reference: String? = nil) {
        self.senderID = senderID
        self.senderName = senderName
        self.body = body
        self.kind = kind
        self.reference = reference
    }

    /// The protocol boundary's mapping: only a trusted steer reads as one.
    public init(senderID: String?, senderName: String, body: String, isSteer: Bool?, reference: String?) {
        self.init(senderID: senderID, senderName: senderName, body: body, kind: isSteer == true ? .steer : .note, reference: reference)
    }

    /// The host record's words as a card draws them.
    public init(_ delivered: NativeAgentMessage) {
        self.init(senderID: delivered.senderID, senderName: delivered.senderName, body: delivered.body,
                  isSteer: delivered.isSteer, reference: delivered.reference)
    }
}

/// One row of an agent-message card: the message and its id (its bubble's, once wired in).
public struct NativeAgentMessageItem: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var content: NativeAgentMessageContent

    public init(id: String, content: NativeAgentMessageContent) {
        self.id = id
        self.content = content
    }
}

extension NativeAgentMessageContent {
    /// The sender as the card names it, everywhere it shows or is spoken: one short line that
    /// cannot break the header, mirroring the host's own `AgentMessageFraming.label` rule
    /// (Remote cannot import Sessions, so the rule is repeated here, not shared). A name the
    /// sender left blank reads as an agent, never as nobody; the delivered body is untouched.
    public var displayName: String {
        let flat = senderName.unicodeScalars.map { $0 == "[" || $0 == "]" ? " " : ($0.properties.isWhitespace ? " " : Character($0)) }
        let words = String(flat).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !words.isEmpty else { return "An agent" }
        return words.count <= 80 ? words : String(words.prefix(79)) + "…"
    }

    /// The words the open row shows. A message whose thread closed before its summary arrived
    /// shows the card's fixed copy instead: nothing arrived to show. A body that did arrive is
    /// never replaced, whatever the kind.
    public var shownBody: String {
        if !body.isEmpty || kind != .gone { return body }
        let who = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "The \(who.isEmpty ? "agent" : who) finished, but its thread was closed before the summary arrived. What is shown here is all this chat received."
    }

    /// The collapsed row's line: the message's first words, same rules as a work report's. A
    /// closed thread with nothing to show reads as what happened to it.
    public var previewLine: String {
        body.isEmpty && kind == .gone ? "Its thread closed before the summary arrived." : nativePreviewLine(body)
    }

    /// The message as Markdown blocks. The body is opaque: a pasted "[from:" prefix is content, never a header.
    public var blocks: [NativeMarkdownBlock] { nativeMarkdownParse(shownBody).blocks }

    /// "Message from W525, Snapshot reader", or "Message from Ada" for a sender with no
    /// reference: naming a card of one alone wherever one line must.
    public var title: String {
        if let reference, !reference.isEmpty { return "Message from \(reference), \(displayName)" }
        return "Message from \(displayName)"
    }

    /// What Copy and a drag take: whose words they are, then the words.
    public var copyText: String { shownBody.isEmpty ? displayName : "\(displayName)\n\(shownBody)" }
}

/// "2 messages from other agents", or "Message from W525, Snapshot reader" for one alone.
public func nativeAgentMessagesTitle(_ messages: [NativeAgentMessageContent]) -> String {
    if messages.count == 1, let message = messages.first { return message.title }
    return "\(messages.count) messages from other agents"
}

/// A message's first words for a collapsed row: the first line with something to say, without
/// its Markdown markers. A fence or a rule says nothing on its own. Shared by work reports and
/// agent messages so the two cards preview alike.
public func nativePreviewLine(_ source: String) -> String {
    for raw in source.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "#>*- ").union(.whitespaces))
        // A fence or a rule says nothing on its own.
        guard !line.hasPrefix("```"), !line.hasPrefix("~~~"), line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
        let plain = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return plain.map { String($0.characters) } ?? line
    }
    return ""
}

/// Which agent-message cards in a thread are open, and which long ones show in full. Kept by
/// the store once the cards are wired in, so a row the list rebuilds keeps them; its own
/// object, so a toggle redraws only the cards. Keyed by the row's id. Each opens on its own:
/// closing another would move the one just pressed.
@MainActor
@Observable
public final class NativeAgentMessageExpansion {
    public private(set) var open: Set<String> = []
    public private(set) var full: Set<String> = []

    public init() {}

    public func toggle(_ id: String) {
        if open.remove(id) == nil { open.insert(id) } else { full.remove(id) }
    }

    public func showFull(_ id: String) { full.insert(id) }
}
