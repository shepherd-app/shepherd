import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// Subagents (SubagentTray, Subagents, SubagentsDone, SubagentsQueue boards): while a turn's
// subagents run they dock above the composer in the tray, one row each, sharing one card with
// Up next; the thread keeps a line where they started and one where they finished, and both
// open the inspector. The tray stays until your next message once every run has finished. A
// subagent never asks the user: one that has a question says so quietly on its row, and its
// parent answers it or asks the user in its own thread.

/// What the tray and the thread's record ask the thread to do. `inspect` opens (or closes) the
/// inspector for a run; `steer` opens it with its Steer field focused.
struct SubagentActions {
    var inspect: (ChildRun) -> Void
    var command: (ChildRun, NativeSubagentAction, String?, NativeThreadDelivery?) -> Void
    var steer: ((ChildRun) -> Void)? = nil
    /// The run open in the inspector: its tray row wears the selection.
    var inspectedRunID: String? = nil
}

extension EnvironmentValues {
    /// Whether the thread takes commands from its tray (Steer, Stop): its agent is on screen
    /// and its host supports them. An environment value the rows read, so switching agents
    /// redraws the rows and not the turns around them.
    @Entry var threadActionsEnabled = true
}

/// The tray's own view state: collapsed, and whether a long tray shows every run.
@MainActor
@Observable
final class SubagentTrayState {
    var collapsed = false
    var expanded = false
}

/// The tray's rows as the dock draws them: the first `shownRows` and "Show N more" for a long
/// tray, every row once expanded (scrolling past `AppLayout.trayExpandedMaxRows`). An item holds the
/// store's row; its drawn value (`SubagentPresentation.row`) is made as the row is built, so a
/// workflow of hundreds of runs presents the rows in view and not every row on every change.
enum SubagentTrayLayout {
    enum Item: Equatable, Identifiable {
        case run(NativeTrayRow)
        case more(hidden: Int, expanded: Bool)

        var id: String {
            switch self {
            case .run(let run): run.id
            case .more: "tray.more"
            }
        }
    }

    static func items(_ runs: [NativeTrayRow], expanded: Bool) -> [Item] {
        let shown = NativeSubagentTray.shownRows
        guard runs.count > shown else { return runs.map(Item.run) }
        if expanded { return runs.map(Item.run) + [.more(hidden: 0, expanded: true)] }
        return runs.prefix(shown).map(Item.run) + [.more(hidden: runs.count - shown, expanded: false)]
    }
}

/// The tray section of the composer's dock.
struct SubagentTrayView: View {
    let tray: NativeSubagentTray
    let state: SubagentTrayState
    let runs: [ChildRun]
    let actions: SubagentActions
    var goalPresent = false

    var body: some View {
        let summary = SubagentPresentation.summary(tray)
        let items = SubagentTrayLayout.items(tray.rows, expanded: state.expanded)
        VStack(spacing: 0) {
            SHSubagentTray(summary, collapsed: state.collapsed,
                           onToggle: { withSHAnimation(.disclosure) { state.collapsed.toggle() } }) {
                if state.expanded, tray.rows.count > AppLayout.trayExpandedMaxRows {
                    // A workflow of hundreds of runs scrolls inside, building only the rows on screen.
                    ScrollView {
                        LazyVStack(spacing: 0) { list(items.dropLast()) }
                    }
                    .frame(height: CGFloat(AppLayout.trayExpandedMaxRows) * SHSubagentTrayMetrics.pointer.rowHeight)
                    if let last = items.last { item(last) }
                } else {
                    VStack(spacing: 0) { list(items[...]) }
                }
            }
            // A goal folds the busywork, but keeps a child's question to its parent visible.
            if goalPresent && state.collapsed {
                let waiting = tray.rows.filter { if case .asked = $0.line { true } else { false } }.map(SubagentTrayLayout.Item.run)
                list(waiting[...])
            }
        }
        .onChange(of: goalPresent, initial: true) { _, present in
            if present { state.collapsed = true }
        }
    }

    private func list(_ items: ArraySlice<SubagentTrayLayout.Item>) -> some View {
        ForEach(items) { item($0) }
    }

    @ViewBuilder private func item(_ item: SubagentTrayLayout.Item) -> some View {
        // One view per element: a container whatever the item is.
        VStack(spacing: 0) {
            switch item {
            case .run(let row):
                // Found as the row is built: the rows in view, not an index of every run per change.
                if let run = runs.first(where: { $0.id == row.id }) {
                    SubagentTrayRow(value: SubagentPresentation.row(row), run: run, selected: run.runID == actions.inspectedRunID, actions: actions)
                        .equatable()
                }
            case .more(let hidden, let expanded):
                SHSubagentTrayMoreRow(hidden: hidden, expanded: expanded) {
                    withSHAnimation(.disclosure) { state.expanded.toggle() }
                }
            }
        }
    }
}

/// One run's row: it compares by what it draws, so a poll that leaves a run alone skips it.
/// Its live controls sit on hover and in its context menu and accessibility actions.
struct SubagentTrayRow: View, Equatable {
    let value: SHSubagentTrayRun
    let run: ChildRun
    let selected: Bool
    let actions: SubagentActions
    /// Draws the pointer's hover controls from the start (previews and tests; the pointer sets it live).
    var hovering = false
    @Environment(\.threadActionsEnabled) private var enabled

    nonisolated static func == (a: SubagentTrayRow, b: SubagentTrayRow) -> Bool {
        a.value == b.value && a.selected == b.selected && a.run.paused == b.run.paused && a.run.state == b.run.state
    }

    var body: some View {
        // A run waiting on its parent's answer has finished its process, but it is still going: the
        // user can steer it (speaking over its parent) and stop it (closing its question).
        let live = nativeRunPhase(run).isLive
        // The same Steer command either way; a run that asked its parent has it called Reply.
        let words = nativeRunSteerWords(run)
        let steer = { (actions.steer ?? actions.inspect)(run) }
        SHSubagentTrayRow(value, selected: selected, enabled: enabled, hovering: hovering, actions: SHSubagentTrayActions(
            open: { actions.inspect(run) },
            steer: live ? steer : nil, steerLabel: words.label(value.name), steerHelp: words.help,
            stop: live ? { actions.command(run, .cancel, nil, nil) } : nil))
            .contextMenu {
                Button(selected ? "Close the Inspector" : "Open") { actions.inspect(run) }
                if live { Button(words.verb, action: steer).disabled(!enabled).help(words.help ?? "") }
                ForEach(nativeRunControls(run), id: \.self) { control in
                    Button(control.title, role: control == .stop ? .destructive : nil) {
                        actions.command(run, control.action, nil, nil)
                    }
                    .disabled(!enabled)
                }
            }
            .accessibilityActions {
                if enabled {
                    if live { Button(words.verb, action: steer) }
                    ForEach(nativeRunControls(run), id: \.self) { control in
                        Button(control.title) { actions.command(run, control.action, nil, nil) }
                    }
                }
            }
    }
}

/// The card above the composer: the goal, the tray, then Up next, in one card (SubagentsQueue).
/// It reads whether the tray shows, never the runs: the rows move with each child tool call
/// (`DockedTray` reads them), and the dock and the composer around it stay as they were.
struct ComposerDock<Queue: View>: View {
    let store: NativeThreadStore
    let trayState: SubagentTrayState
    let actions: SubagentActions?
    let showsQueue: Bool
    var goalActive = true
    @ViewBuilder let queue: () -> Queue

    var body: some View {
        if store.hasGoal || (store.hasTray && actions != nil) {
            SHDockStack(showsTray: true, showsQueue: showsQueue) {
                VStack(spacing: 0) {
                    if store.hasGoal {
                        ThreadGoalCard(store: store, active: goalActive, framed: false)
                    }
                    if store.hasTray, let actions {
                        DockedTray(store: store, state: trayState, actions: actions)
                    }
                }
            } queue: {
                queue()
            }
        } else {
            // Up next alone draws its own card.
            queue()
        }
    }
}

/// The tray in the dock, reading the store's tray and runs itself: a child's tool call redraws
/// this and its changed rows alone.
private struct DockedTray: View {
    let store: NativeThreadStore
    let state: SubagentTrayState
    let actions: SubagentActions

    var body: some View {
        if let tray = store.tray {
            SubagentTrayView(tray: tray, state: state, runs: store.subagents, actions: actions, goalPresent: store.hasGoal)
                .overlay(alignment: .top) {
                    if store.hasGoal { SHHairline(color: Color.sh.lineStrong) }
                }
        }
    }
}
