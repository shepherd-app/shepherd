import SwiftUI
import ShepherdCore
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Opens the pull request a report names. Equal while `key` is, so a card is not drawn again for a closure that was only made again.
public struct WorkReportPullRequests: Equatable {
    let key: AnyHashable
    let action: @MainActor (_ work: Int, _ number: Int) -> (() -> Void)?

    /// `action` is nil for a pull request the host no longer knows, which offers no button.
    public init(key: AnyHashable, action: @escaping @MainActor (_ work: Int, _ number: Int) -> (() -> Void)?) {
        self.key = key
        self.action = action
    }

    public static func == (a: Self, b: Self) -> Bool { a.key == b.key }
}

extension EnvironmentValues {
    /// Which of the thread's reports are open.
    @Entry public var workReportExpansion: NativeWorkReportExpansion? = nil
    @Entry public var workReportPullRequests: WorkReportPullRequests? = nil
    /// The lead whose work the thread's reports name, for quieting handled escalations.
    @Entry public var workReportLead: OrchestratorLead? = nil
}

/// What dispatched threads sent back in one delivery (WorkReturnCard), where a message from the person would stand. `Code` is the
/// app's fenced-block renderer.
public struct WorkReportCard<Code: SHProseCode>: View, Equatable {
    let reports: [NativeWorkReport]
    /// When they arrived, ms.
    let at: Double?
    @Environment(\.workReportLead) private var lead

    public init(reports: [NativeWorkReport], at: Double?) {
        self.reports = reports
        self.at = at
    }

    nonisolated public static func == (a: Self, b: Self) -> Bool { a.reports == b.reports && a.at == b.at }

    public var body: some View {
        let title = nativeWorkReportsTitle(reports)
        let time = at.map { nativeClockText($0, meridiem: Self.meridiem) }
        let several = reports.count > 1
        SHWorkReportCard(title: several ? title : nil, time: time, label: title) {
            ForEach(reports) { report in
                WorkReportRow<Code>(report: report, time: several ? nil : time, ruled: report.id != reports.first?.id,
                                   resolved: nativeWorkReportIsResolved(report, sentAt: at, in: lead))
            }
        }
    }

    private static var meridiem: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }
}

private struct WorkReportRow<Code: SHProseCode>: View {
    let report: NativeWorkReport
    let time: String?
    let ruled: Bool
    let resolved: Bool
    @Environment(\.workReportExpansion) private var expansion
    @Environment(\.workReportPullRequests) private var pullRequests
    @Environment(\.shThreadLinks) private var threads
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var ownExpansion = NativeWorkReportExpansion()
    @State private var copied = false

    private var narrow: Bool {
        #if os(iOS)
        sizeClass != .regular
        #else
        false
        #endif
    }

    var body: some View {
        let state = expansion ?? ownExpansion
        let open = state.open.contains(report.id)
        // Only an open report asks whether its thread and pull request are still there, so a closed one never redraws for them.
        let thread = open ? report.threadID.flatMap { threads?.links[$0.rawValue.lowercased()] } : nil
        let status: SHWorkReportStatus = resolved ? .resolved : SHWorkReportStatus(report)
        SHWorkReportRow(status: status, work: report.workLabel, title: report.title, line: resolved ? "" : report.previewLine,
                        time: time, note: open ? report.clippedNote(threadIsOpen: thread != nil) : nil, isOpen: open,
                        isFull: state.full.contains(report.id), narrow: narrow, ruled: ruled, actions: open ? actions(thread) : [],
                        toggle: { state.toggle(report.id) }, showFull: { state.showFull(report.id) }) {
            WorkReportBody<Code>(report: report).equatable()
        }
        .shAnimation(.disclosure, value: open)
    }

    private func actions(_ thread: SHThreadLink?) -> [SHWorkReportAction] {
        var actions: [SHWorkReportAction] = []
        if let thread, let threads {
            actions.append(SHWorkReportAction("Open thread", spoken: "Open \(report.workLabel)’s thread") { threads.open(thread.id) })
        }
        if let number = report.pullRequestNumber, let open = pullRequests?.action(report.work, number) {
            actions.append(SHWorkReportAction("PR #\(number)", spoken: "Open pull request \(number)", run: open))
        }
        #if os(macOS)
        // Touch copies from a selection, as the boards draw it.
        if !report.body.isEmpty {
            actions.append(SHWorkReportAction(copied ? "Copied" : "Copy report", spoken: copied ? "Copied" : "Copy \(report.workLabel)’s report") {
                copyToClipboard(report.body)
                copied = true
            })
        }
        #endif
        return actions
    }
}

/// The report's words, parsed when it opens. They are another agent's: no live pages and no pictures from the host.
private struct WorkReportBody<Code: SHProseCode>: View, Equatable {
    let report: NativeWorkReport

    nonisolated static func == (a: Self, b: Self) -> Bool { a.report == b.report }

    var body: some View {
        SHAgentProse<Code>(ProseBlocks.styled(report.blocks), maxWidth: .infinity)
            .environment(\.shProseHTML, false)
            .environment(\.shProsePictures, nil)
            #if os(macOS)
            .environment(\.shProseSize, .small)
            #endif
    }
}

extension SHWorkReportStatus {
    init(_ report: NativeWorkReport) {
        switch report.status {
        case .finished: self = .finished
        case .failed: self = .failed
        case .needsYou: self = .needsYou
        case .quiet: self = .quiet
        }
    }
}
