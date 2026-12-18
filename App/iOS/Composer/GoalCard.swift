import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// The goal's chip, centered above the composer (GoalChip board). On iPad it opens a popover with
/// the goal and its controls; on iPhone the same panel as a sheet.
struct ThreadGoalChip: View {
    let store: NativeThreadStore
    let active: Bool
    var size: SHGoalSize = .touch
    @State private var open = false
    /// The panel's measured height: the iPhone sheet fits it, as the context sheet does.
    @State private var panelHeight: CGFloat = 0
    /// A thread iPad keeps mounted behind the selected one presents nothing (`threadDetailActive`).
    @Environment(\.threadDetailActive) private var detailActive

    private var enabled: Bool {
        active && store.ready && store.supportedActions.contains("goal") && !store.busy && store.loadError == nil
    }

    var body: some View {
        if let goal = store.goal {
            SHGoalChip(state: goal.cardState, time: goal.timeLabel, note: goal.chipNote, size: size,
                       clockStart: goal.clockStart, wakesAt: goal.restingUntilDate) { open = true }
                .popover(isPresented: $open.whenActive(detailActive), arrowEdge: .bottom) {
                    if let goal = store.goal {
                        SHGoalPanel(state: goal.cardState, status: goal.statusLine(), text: goal.text,
                                    note: goal.panelNote, detail: goal.detailLabel(), size: size, enabled: enabled,
                                    resumeEnabled: store.dialogs.isEmpty,
                                    pause: { act(.pause, goal: goal) },
                                    resume: { act(.resume, goal: goal) },
                                    turnOff: { act(.clear, goal: goal); open = false })
                            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { panelHeight = $0 }
                            .presentationDetents(panelHeight > 0 ? [.height(panelHeight)] : [.medium])
                            .presentationDragIndicator(.visible)
                    }
                }
                .onChange(of: store.goalID) { _, id in if id == nil { open = false } }
        }
    }

    private func act(_ action: NativeGoalAction, goal: NativeGoal) {
        guard enabled else { return }
        Task { await store.goalAction(action, displayedGoal: goal) }
    }
}

/// Structured goal records read as quiet dividers on both the parent and child transcripts.
struct GoalRecordLine: View {
    let record: NativeGoalRecord

    init(text: String) { record = NativeGoalRecord(text) }

    var body: some View {
        // The goal the user set reads as their sent message; checks and outcomes stay quiet dividers.
        if let submitted = record.submitted { SHSentGoal(submitted) } else { divider }
    }

    private var divider: some View {
        VStack(spacing: SH.Space.s) {
            HStack(spacing: SH.Space.m) {
                SHHairline().frame(minWidth: SH.Space.l)
                Text(record.line).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .multilineTextAlignment(.center)
                    .lineLimit(record.isClosing ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .layoutPriority(1)
                SHHairline().frame(minWidth: SH.Space.l)
            }
            if let evidence = record.evidence {
                DisclosureGroup {
                    Text(evidence).font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                } label: {
                    if record.showsDetails { Text("Details") } else { Text("Evidence") }
                }
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .tint(Color.sh.textSecondary)
            }
        }
        .padding(.vertical, SH.Space.xs)
    }
}

extension NativeGoal {
    var cardState: SHGoalState {
        switch state {
        case .ready: .ready
        case .working: isResting ? .resting : .working
        case .checking: .checking
        case .met: .met
        case .paused: .paused
        case .needsYou: .needsYou
        }
    }

    /// The panel's header line: "Working, 6m 40s", "Resting, wakes in 12m", "Needs you".
    func statusLine(at date: Date = Date()) -> String {
        if let wakes = restingUntilDate { return "Resting, " + SHGoalChip.wakesText(at: wakes, now: date) }
        return cardState.spokenText(time: timeLabel(at: date))
    }
}
