import Foundation
import Observation
import ShepherdProtocol

// How a client draws what dispatched threads sent back (`NativeWorkReport`): never as the person's own message. Only the host's
// batch says a message is one; its words are never matched.

extension NativeWorkReport {
    /// "W14", as people and models say it.
    public var workLabel: String { "W\(work)" }

    /// The collapsed row's line: the report's first words, from the original start when the body is only its end.
    public var previewLine: String {
        let source = clippedSummary ?? body
        for raw in source.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "#>*- ").union(.whitespaces))
            // A fence or a rule says nothing on its own.
            guard !line.hasPrefix("```"), !line.hasPrefix("~~~"), line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let plain = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            return plain.map { String($0.characters) } ?? line
        }
        return ""
    }

    /// The report as Markdown blocks. A body that lost its start opens with "…", and in the fence it was cut inside of, so the rest
    /// does not read inside out.
    public var blocks: [NativeMarkdownBlock] {
        guard clippedSummary != nil else { return nativeMarkdownParse(body).blocks }
        let fences = body.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.drop { $0 == " " }.hasPrefix("```") }
        var blocks = nativeMarkdownParse(fences.count.isMultiple(of: 2) ? body : "```\n" + body).blocks
        switch blocks.first {
        case .paragraph(let text): blocks[0] = .paragraph("…" + text)
        case .code(let text, let language): blocks[0] = .code("…" + text, language: language)
        default: blocks.insert(.paragraph("…"), at: 0)
        }
        return blocks
    }

    /// Said above a body that lost its start.
    public func clippedNote(threadIsOpen: Bool) -> String? {
        guard clippedSummary != nil else { return nil }
        return "This report was long, so its beginning was left out." + (threadIsOpen ? " The thread has all of it." : "")
    }
}

/// "3 threads reported back", or "Report from W14, Find why…" for one alone.
public func nativeWorkReportsTitle(_ reports: [NativeWorkReport]) -> String {
    if reports.count == 1, let report = reports.first { return "Report from \(report.workLabel), \(report.title)" }
    return "\(reports.count) threads reported back"
}

extension NativeUserBubble {
    /// What Copy and a drag take: a message's words, or the reports it carries without the host's framing.
    public var copyText: String {
        workReports.isEmpty ? text : workReports.map { "\($0.workLabel) \($0.title)\n\($0.body)" }.joined(separator: "\n\n")
    }
}

extension NativeQueuedMessage {
    /// Whether Up next offers Edit: a person's message still waiting. What threads reported is read-only, since its text is the
    /// host's framing and an edit would turn it into the person's words.
    public var isEditable: Bool { state == .queued && workReports.isEmpty }

    /// How it reads in Up next: a capture as its note, a delivery of reports as its card's title, anything else as typed.
    public var queueLine: String {
        let reports = workReports
        return reports.isEmpty ? NativeCaptureCard.queuePreview(text) : nativeWorkReportsTitle(reports)
    }
}

/// Which reports in a thread are open, and which long ones show in full. Kept by the store, so a row the list rebuilds keeps them;
/// its own object, so a toggle redraws only the cards. Each opens on its own: closing another would move the one just pressed.
@MainActor
@Observable
public final class NativeWorkReportExpansion {
    public private(set) var open: Set<UUID> = []
    public private(set) var full: Set<UUID> = []

    public init() {}

    public func toggle(_ id: UUID) {
        if open.remove(id) == nil { open.insert(id) } else { full.remove(id) }
    }

    public func showFull(_ id: UUID) { full.insert(id) }
}
