import SwiftUI

// A Project coordinator's typed task reference in prose (ProjectLead-Question, -Resolved: "The [Reading list research] and the ..."):
// a standard Markdown link whose URL names the Project and the task, `[words](shepherd-project-task://<projectID>/<taskID>)`.
// The Project conversation hands this file the references that resolve against the owner's CURRENT Project; each is drawn as the
// same inline chip a thread link is (`SHThreadChipParagraph`, ThreadLinkA): the task's status dot and its current title. A link not
// in that table (stale, another Project's, malformed, or only half written while a reply streams) is drawn as the plain words,
// never as a link. Every other thread has no table and draws links as it always did.

/// The references of one Project's conversation that resolve now, keyed by their exact URL. The chip shows the task's own
/// current title (owner data), never the words the model wrote, so a renamed or duplicated title still names the right task.
public struct SHProseTaskLinks: Equatable, Sendable {
    public struct Link: Equatable, Sendable {
        public let title: String
        public let tone: SHLeadTaskCard.Tone
        /// A paragraph that is only this link draws the conversation's card for it (`shProseTaskCard`) instead of a chip: a design
        /// the Project made (Projects · Designs "2 · Done").
        public let card: Bool
        public init(title: String, tone: SHLeadTaskCard.Tone, card: Bool = false) { self.title = title; self.tone = tone; self.card = card }
    }

    public static let scheme = "shepherd-project-task"
    public var links: [String: Link]
    public init(links: [String: Link]) { self.links = links }

    /// Whether `text` carries a reference: a cheap test before any run is walked.
    static func hasReference(_ text: AttributedString) -> Bool {
        text.runs.contains { $0.link?.scheme == scheme }
    }

    /// The link `url` names, when it resolves in this Project now.
    func link(_ url: URL) -> Link? { url.scheme == Self.scheme ? links[url.absoluteString] : nil }

    /// The one reference `text` is made of (nothing else but white space), as its exact URL; nil for anything else.
    static func soleReference(_ text: AttributedString) -> String? {
        var found: URL?
        for run in text.runs {
            if let url = run.link {
                guard url.scheme == scheme, found == nil || found == url else { return nil }
                found = url
            } else if !String(text[run.range].characters).allSatisfy(\.isWhitespace) {
                return nil
            }
        }
        return found?.absoluteString
    }

    /// The card a paragraph made only of `text`'s reference draws, when that reference resolves to one.
    func card(_ text: AttributedString) -> String? {
        guard let url = Self.soleReference(text), links[url]?.card == true else { return nil }
        return url
    }

    /// `text` with every reference reduced to its plain words.
    static func inert(_ text: AttributedString) -> AttributedString {
        var text = text
        for run in text.runs where run.link?.scheme == scheme {
            text[run.range].link = nil
            text[run.range].foregroundColor = nil
        }
        return text
    }
}

extension EnvironmentValues {
    /// nil in every ordinary thread. Set only by a Project's conversation.
    @Entry public var shProseTaskLinks: SHProseTaskLinks? = nil
    /// Draws the card for a reference whose link asks for one (`SHProseTaskLinks.Link.card`), by its exact URL. nil: chips only.
    @Entry public var shProseTaskCard: (@MainActor (String) -> AnyView)? = nil
}
