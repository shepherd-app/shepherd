import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// The goal's chip, centered above the composer (GoalChip board). It opens a popover with the goal and
/// its controls, and stays while a question takes the field's place.
struct ThreadGoalChip: View {
    let store: NativeThreadStore
    let active: Bool
    @State private var open = false

    var body: some View {
        if let goal = store.goal {
            SHGoalChip(state: goal.cardState, time: goal.timeLabel, note: goal.chipNote,
                       clockStart: goal.clockStart, wakesAt: goal.restingUntilDate) { open = true }
                .popover(isPresented: $open, arrowEdge: .top) {
                    ThreadGoalPanel(store: store, active: active) { open = false }
                }
                .onChange(of: store.goalID) { _, id in if id == nil { open = false } }
        }
    }
}

/// What the chip opens: the store's goal, read again so the panel follows it while it is open.
struct ThreadGoalPanel: View {
    let store: NativeThreadStore
    let active: Bool
    var close: () -> Void = {}

    private var enabled: Bool {
        active && store.ready && store.supportedActions.contains("goal") && !store.busy && store.loadError == nil
    }

    var body: some View {
        if let goal = store.goal {
            SHGoalPanel(state: goal.cardState, status: goal.statusLine(), text: goal.text,
                        note: goal.panelNote, detail: goal.detailLabel(), enabled: enabled,
                        resumeEnabled: store.dialogs.isEmpty,
                        pause: { act(.pause, goal: goal) },
                        resume: { act(.resume, goal: goal) },
                        turnOff: { act(.clear, goal: goal); close() })
        }
    }

    private func act(_ action: NativeGoalAction, goal: NativeGoal) {
        guard enabled else { return }
        Task { await store.goalAction(action, displayedGoal: goal) }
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

/// A recorded goal condition or check is a quiet break in the conversation, not tool output.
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

/// Keep the clock's observation out of the toolbar's other controls.
struct ThreadGoalHeader: View {
    let store: NativeThreadStore

    var body: some View {
        if let goal = store.goal, goal.isActive { SHGoalHeaderPill(time: goal.timeLabel, clockStart: goal.clockStart) }
    }
}
