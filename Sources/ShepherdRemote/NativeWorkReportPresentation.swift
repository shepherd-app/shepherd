import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

// How a client draws what dispatched threads sent back (`NativeWorkReport`): never as the person's own message. Only the host's
// batch says a message is one; its words are never matched.

extension NativeWorkReport {
    /// "W14", as people and models say it.
    public var workLabel: String { "W\(work)" }

    /// The collapsed row's line: the report's first words, from the original start when the body is only its end.
    public var previewLine: String { nativePreviewLine(clippedSummary ?? body) }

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

/// Whether a delivered escalation (needs you, failed, may be stuck) reads as handled.
/// Finished reports never resolve: they are ordinary returns, not calls to act.
/// Resolution needs deliberate evidence after the delivery, scoped to this lead, work and
/// occurrence: the lead recorded handling through the delivery (`resolvedThrough`, kept even
/// after the row trims or clears), or the person explicitly cleared its thread. Older states
/// without the index fall back to the work's own movement past the delivery, with its detail
/// changed. Done alone is not enough (W574 sat done with its retention detail before and
/// after its deletion), and a missing worker alone proves nothing. A strictly newer
/// escalation stays loud, and a handled card never goes loud again. Pure, so saved cards
/// resolve the same on reload and on live lead changes.
public func nativeWorkReportIsResolved(_ report: NativeWorkReport, sentAt: Double?, in lead: OrchestratorLead?) -> Bool {
    guard report.status != .finished, [.needsYou, .failed, .quiet].contains(report.status) else { return false }
    guard let sentAt else { return false }
    guard let lead else { return false }
    if let handledThrough = lead.resolvedThrough[report.work] {
        return sentAt <= handledThrough.timeIntervalSince1970 * 1000
    }
    guard let work = lead[report.work] else {
        guard let thread = report.threadID else { return false }
        return lead.clearedThreads.contains(thread)
    }
    let movedAt = work.updatedAt.timeIntervalSince1970 * 1000
    guard movedAt > sentAt else { return false }
    // A deletion stopping open work, or an invalidation rewriting the row, is absence or a
    // new failure — never handling of the prior escalation — even though the timestamp and
    // detail moved into a settling shape.
    guard work.detail != OrchestratorWork.deletedDetail && work.detail != OrchestratorWork.invalidatedDetail else { return false }
    if report.status == .quiet {
        guard !work.reminded else { return false }
    } else {
        let deliveredDetail = report.clippedSummary ?? OrchestratorWork.firstLine(report.body)
        guard work.detail != deliveredDetail else { return false }
    }
    switch work.state {
    case .working, .inReview, .merged, .done, .stopped: return true
    case .waiting, .needsYou, .failed: return false
    }
}

/// The resolved occurrences among delivered reports, by report ID.
public func nativeResolvedWorkReports(_ reports: [(report: NativeWorkReport, sentAt: Double?)], in lead: OrchestratorLead?) -> Set<UUID> {
    guard lead != nil else { return [] }
    return Set(reports.compactMap { report, sentAt in
        nativeWorkReportIsResolved(report, sentAt: sentAt, in: lead) ? report.id : nil
    })
}

extension NativeUserBubble {
    /// What Copy and a drag take: a message's words, the reports it carries without the host's
    /// framing, or another agent's words with whose they are.
    public var copyText: String {
        if !workReports.isEmpty { return workReports.map { "\($0.workLabel) \($0.title)\n\($0.body)" }.joined(separator: "\n\n") }
        if let agentMessage { return agentMessage.copyText }
        return text
    }
}

extension NativeQueuedMessage {
    /// Whether Up next offers Edit: a person's message still waiting. What threads reported, or what another agent sent, is
    /// read-only: an edit would turn delivered words into the person's.
    public var isEditable: Bool { state == .queued && workReports.isEmpty && agentMessage == nil }

    /// How it reads in Up next: a capture as its note, a delivery of reports as its card's title, another agent's message as
    /// its card's title, anything else as typed.
    public var queueLine: String {
        if let delivered = agentMessage { return nativeAgentMessagesTitle([NativeAgentMessageContent(delivered)]) }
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
