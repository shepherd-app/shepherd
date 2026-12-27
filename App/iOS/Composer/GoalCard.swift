import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

/// The goal's chip, centered above the composer (GoalChip board). On iPad it opens a popover with
/// the goal and its controls; on iPhone the same panel as a sheet.
struct ThreadGoalChip: View {
    let store: NativeThreadStore
    let active: Bool
    var size: SHGoalSize = .touch
    /// Whether the panel is open: the window's (`ComposerPresentation`), so it outlives a fold or a resize.
    @Binding var open: Bool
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
