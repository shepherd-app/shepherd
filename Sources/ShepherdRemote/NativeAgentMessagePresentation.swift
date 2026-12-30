import Foundation
import Observation
import ShepherdProtocol

// How a client draws a message another agent sent (`agent_send`, `agent_steer`, a Fleet
// message or result): as that agent's own compact card, never as the person's message and
// never with the person's edit/retry actions. Only the host's structured field says a message
// is one; its words are never matched, so a paste of a framed message stays the person's.

/// What an agent-message card draws. Standalone inputs mirroring the forthcoming
/// `ShepherdProtocol.NativeAgentMessage` field for field (`senderID`, `senderName`, `body`),
/// which the host API supplies separately. When it lands, the card takes the protocol type
/// and this goes away; the rules below move onto it unchanged.
public struct NativeAgentMessageContent: Equatable, Hashable, Sendable {
    /// The sender's thread, when it is one this client could open.
    public var senderID: String?
    public var senderName: String
    /// The sender's original words, untrusted prose.
    public var body: String

    public init(senderID: String?, senderName: String, body: String) {
        self.senderID = senderID
        self.senderName = senderName
        self.body = body
    }
}

extension NativeAgentMessageContent {
    /// The sender as the card names it. A name the sender left blank reads as an agent, never as nobody.
    public var displayName: String {
        let name = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "An agent" : name
    }

    /// The collapsed row's line: the message's first words, same rules as a work report's.
    public var previewLine: String { nativePreviewLine(body) }

    /// The message as Markdown blocks. The body is opaque: a pasted "[from:" prefix is content, never a header.
    public var blocks: [NativeMarkdownBlock] { nativeMarkdownParse(body).blocks }

    /// "Message from Ada", naming the card wherever one line must (its label, Up next, a preview).
    public var title: String { "Message from \(displayName)" }

    /// What Copy and a drag take: whose words they are, then the words.
    public var copyText: String { body.isEmpty ? displayName : "\(displayName)\n\(body)" }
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
/// object, so a toggle redraws only the cards. Keyed by the card's id (its bubble's). Each
/// opens on its own: closing another would move the one just pressed.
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
