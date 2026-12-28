import SwiftUI
import AppKit
import ShepherdUI
import ShepherdViews
import ShepherdProtocol
import ShepherdRemote

/// Consecutive activity lines (SHThread, ToolRows: one quiet line per burst of work), each
/// expanding to its calls. The running call's line is the thread's live indicator (LiveText).
struct ActivityLinesView: View, Equatable {
    let bursts: [NativeActivityBurst]
    var review: ((String) -> Void)?
    /// Lines that stream in once the turn is on screen make their entrance.
    var entering = false

    /// A Project conversation's resolver for typed references; nil in every ordinary thread.
    var cards: ProjectActionCards?

    /// The call whose plan is the turn's latest explicit one (`NativeTurnPresentation.latestProjectPlan`). Its Steps card is drawn
    /// here; an earlier update to the plan is superseded and draws nothing, so no plan row is ever drawn twice and none as an
    /// activity line. nil in a turn with no plan.
    var planCallID: String?

    /// What each typed reference in these bursts resolves to now. Part of equality, so the line redraws when a task changes.
    private var resolutions: [ProjectActionResolver.Card?] {
        guard let cards else { return [] }
        return bursts.map { $0.calls.first?.projectAction.flatMap(cards.resolved) }
    }

    /// Whether no burst draws anything: each is a Project receipt that resolves to no card (a gone task, or one its reply names as a
    /// chip) or a plan a later one supersedes. The turn then leaves the item out, so its spacing doesn't stand in for it.
    var drawsNothing: Bool {
        let resolutions = resolutions
        return bursts.indices.allSatisfy { index in
            guard bursts[index].calls.count == 1, let call = bursts[index].calls.first else { return false }
            if call.projectPlan != nil { return call.id != planCallID }
            if call.projectAction != nil, cards != nil { return resolutions[index] == nil }
            return false
        }
    }

    static func == (lhs: ActivityLinesView, rhs: ActivityLinesView) -> Bool {
        lhs.bursts == rhs.bursts && lhs.entering == rhs.entering && lhs.planCallID == rhs.planCallID && (lhs.review == nil) == (rhs.review == nil)
            && lhs.resolutions == rhs.resolutions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppLayout.activitySpacing) {
            ForEach(Array(bursts.enumerated()), id: \.element.id) { index, burst in
                if let call = burst.calls.first, burst.calls.count == 1, let plan = call.projectPlan {
                    if call.id == planCallID {
                        SHLeadStepsCard(steps: plan.steps.map { .init(text: $0.text, state: Self.state($0.state)) }).shArrival(entering)
                    }
                } else if burst.calls.first?.projectAction != nil, burst.calls.count == 1, let cards {
                    // A Project tool's typed result: the task or Space card when it still resolves, else nothing (a gone task is
                    // never redrawn from its old receipt).
                    if let card = resolutions[index] { cards.card(card).shArrival(entering) }
                } else if let board = burst.calls.first?.designBoard, burst.calls.count == 1 {
                    BoardCardView(id: board) { ActivityLineView(burst: burst, review: review).equatable() }.shArrival(entering)
                } else {
                    ActivityLineView(burst: burst, review: review).equatable().shArrival(entering)
                }
            }
        }
    }
}

extension ActivityLinesView {
    static func state(_ state: NativeProjectPlan.State) -> SHLeadStepsCard.State {
        switch state {
        case .pending: .pending
        case .current: .current
        case .done: .done
        case .failed: .failed
        }
    }
}

/// One burst of tool work (SHThread board): `ThreadActivityLine`, with what only the Mac adds: a design look's own line, and the
/// output sheet at a desktop window's size.
struct ActivityLineView: View, Equatable {
    let burst: NativeActivityBurst
    /// Opens the review pane at a file an edit or write touched.
    var review: ((String) -> Void)?
    private let expanded: Bool
    private let expandedCalls: Set<String>
    private let didPrepareInputs: ((Int) -> Void)?

    /// `expanded` and `expandedCalls` open the line, and calls in it, from the start. `didPrepareInputs` is an instance-local
    /// diagnostic: how many calls an opened line prepared.
    init(burst: NativeActivityBurst, review: ((String) -> Void)? = nil, expanded: Bool = false, expandedCalls: Set<String> = [],
         didPrepareInputs: ((Int) -> Void)? = nil) {
        self.burst = burst
        self.review = review
        self.expanded = expanded
        self.expandedCalls = expandedCalls
        self.didPrepareInputs = didPrepareInputs
    }

    static func == (lhs: ActivityLineView, rhs: ActivityLineView) -> Bool {
        lhs.burst == rhs.burst && (lhs.review == nil) == (rhs.review == nil)
    }

    var body: some View {
        if burst.kind == .lookedAt {
            LookedAtLineView(burst: burst) { line }
        } else {
            line
        }
    }

    private var line: some View {
        ThreadActivityLine(burst: burst, review: review, expanded: expanded, expandedCalls: expandedCalls, didPrepareInputs: didPrepareInputs,
                           imageDetails: { AnyView(ReceivedImages(refs: $0.observationImages)) }) { output, close in
            ToolOutputSheet(title: output.title, output: output.text, truncated: output.truncated, close: close)
        }
    }
}

/// The full output of one call ("… n more lines", Open Output), or its raw arguments.
struct ToolOutputSheet: View {
    let title: String
    let output: String
    let truncated: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SH.Space.l) {
                Text(title).font(Font.sh(.mono, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Copy") {
                    copyToClipboard(output)
                }
                .buttonStyle(SHButtonStyle(.secondary, size: .s))
                Button("Done", action: close).buttonStyle(SHButtonStyle(.primary, size: .s)).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, SH.Space.xl)
            .frame(height: AppLayout.headerHeight)
            .overlay(alignment: .bottom) { SHHairline() }
            ScrollView([.vertical, .horizontal]) {
                Text(output).font(Font.sh(.code)).lineSpacing(SHTextStyle.code.lineSpacing).foregroundStyle(Color.sh.textSecondary)
                    .textSelection(.enabled).fixedSize().padding(SH.Space.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if truncated {
                Text("The host left part of this output out; the full text is in the agent's session file.")
                    .font(Font.sh(.caption)).foregroundStyle(Color.sh.textTertiary).padding(SH.Space.l)
            }
        }
        .frame(minWidth: AppLayout.toolOutputMinWidth, idealWidth: AppLayout.toolOutputIdealWidth,
               minHeight: AppLayout.toolOutputMinHeight, idealHeight: AppLayout.toolOutputIdealHeight)
        .background(Color.sh.bgWindow)
    }
}
