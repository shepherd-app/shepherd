import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The Loops list (LoopsPhone, LoopsPad): a Pick waiting on
// you, the day's digest, then Goals over Runs. A Goal loop's row says its goal, its value now and
// what it waits on; a Run loop's row is an automation's. A host without Loops (or without
// `loops.v1`) lists its automations under Runs.

/// The list itself, the phone's and the iPad's column. `chosen`: the row the iPad shows beside it.
struct LoopsList: View {
    let store: AutomationsStore
    let model: AutomationsModel
    let chosen: AutomationKey?
    let open: (AutomationKey) -> Void
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let pad = chosen != nil
        let goals = model.rows.filter { store.isGoalLoop($0.key) }
        let runs = model.rows.filter { !store.isGoalLoop($0.key) }
        let picks = goals.compactMap { row in store.loops[row.key]?.latest.flatMap { LoopPickLine.make(row.key, name: row.name, cycle: $0) } }
        LazyVStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
            if let failure = store.failure {
                SHBanner(.failed, title: failure.message) {
                    Button("OK") { store.failure = nil }.buttonStyle(.shTouchPill)
                }
            }
            // The iPad's sidebar holds Needs you; its list starts at Goals (LoopsPad).
            if !pad, !picks.isEmpty {
                VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                    SettingsCaption("Needs you", tone: .attention, count: picks.count)
                    SHListCard {
                        ForEach(picks) { pick in
                            LoopPickRowView(pick: pick) { AutomationsHooks.openPick(pick.key, navigator: navigator) }
                        }
                    }
                }
            }
            if !pad, let digest = LoopDigestLine.make(Array(store.digests.values)) {
                SHListCard {
                    SettingsRow("Today’s digest", subtitle: digest, chevron: false)
                }
            }
            if !goals.isEmpty {
                VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                    SettingsCaption("Goals", tone: pad ? .quiet : .loud, count: goals.count)
                        .padding(.horizontal, captionInset)
                    if pad {
                        let lined = ruled(goals)
                        LazyVStack(spacing: SH.Space.xxs) {
                            ForEach(goals) { row in
                                goalRow(row, selected: row.key == chosen).clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
                                    .overlay(alignment: .top) { if lined.contains(row.key) { padRule } }
                            }
                        }
                    } else {
                        SHLazyListCard(goals) { row in goalRow(row, selected: false) }
                    }
                }
            }
            if !runs.isEmpty {
                VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                    SettingsCaption("Runs", tone: pad ? .quiet : .loud, count: runs.count)
                        .padding(.horizontal, captionInset)
                    if pad {
                        let lined = ruled(runs)
                        LazyVStack(spacing: SH.Space.xxs) {
                            ForEach(runs) { row in
                                runRow(row, selected: row.key == chosen).clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
                                    .overlay(alignment: .top) { if lined.contains(row.key) { padRule } }
                            }
                        }
                    } else {
                        SHLazyListCard(runs) { row in runRow(row, selected: false) }
                    }
                }
            }
            if !store.pauseAllHosts.isEmpty {
                SettingsFootnote("Pause all triggers on a host from ···. Schedules, GitHub and slips start nothing while it’s on.")
                    .padding(.horizontal, captionInset)
            }
            ForEach(store.readOnlyNotes, id: \.self) { note in
                SettingsFootnote(note)
                    .padding(.horizontal, captionInset)
            }
        }
    }

    /// What the iPad's captions and footnotes add to their own padding to start on the rows' text (LoopsPad).
    private var captionInset: CGFloat { chosen == nil ? 0 : MobileLayout.settingsRowInset - SH.Space.xs }

    /// The iPad's rows with a hairline above: those that, with the row before them, are not the chosen one.
    private func ruled(_ rows: [AutomationListRow]) -> Set<AutomationKey> {
        Set(zip(rows, rows.dropFirst()).filter { $0.key != chosen && $1.key != chosen }.map { $1.key })
    }

    private var padRule: some View {
        SHHairline().padding(.horizontal, MobileLayout.settingsRowInset)
    }

    private func goalRow(_ row: AutomationListRow, selected: Bool) -> some View {
        let line = store.saved(row.key)?.loop.map { LoopGoalLine.make($0, record: store.loops[row.key], startup: row.startup) }
            ?? LoopGoalLine(goal: "")
        return LoopGoalRow(row: row, line: line, isOn: store.isOn(row), busy: store.busy.contains(row.key), selected: selected,
                           toggle: { store.setEnabled(row.key, $0) }, open: { open(row.key) })
            .equatable()
    }

    private func runRow(_ row: AutomationListRow, selected: Bool) -> some View {
        AutomationAllRow(row: row, isOn: store.isOn(row), busy: store.busy.contains(row.key), selected: selected,
                         toggle: { store.setEnabled(row.key, $0) }, open: { open(row.key) })
            .equatable()
    }
}

/// A loop whose Pick waits on you: its name over "Cycle 7 · 3 options for Cache tax rates", and
/// Pick in lantern. A tap opens the pick.
struct LoopPickRowView: View {
    let pick: LoopPickLine
    let open: () -> Void

    var body: some View {
        let sh = Color.sh
        Button(action: open) {
            HStack(spacing: SH.Space.l) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(pick.name).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary).lineLimit(1)
                    Text(pick.line).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(sh.textSecondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Pick").font(.sh(.ui, weight: .medium)).foregroundStyle(sh.lanternText)
                SettingsChevron()
            }
            .padding(.horizontal, MobileLayout.settingsRowInset)
            .padding(.vertical, MobileLayout.settingsRowPadding)
            .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: 0))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(pick.name), \(pick.line), pick waits on you")
        .accessibilityHint("Opens the options")
    }
}

/// A Goal loop's row (LoopsPhone's Goals): its name over its goal and value now, and what it waits on
/// (a Pick in lantern); its switch flips it without opening it. Off, the name alone turns grey.
struct LoopGoalRow: View, Equatable {
    let row: AutomationListRow
    let line: LoopGoalLine
    let isOn: Bool
    let busy: Bool
    let selected: Bool
    let toggle: (Bool) -> Void
    let open: () -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.row == b.row && a.line == b.line && a.isOn == b.isOn && a.busy == b.busy && a.selected == b.selected
    }

    @MainActor static func color(_ tone: LoopTone) -> Color {
        switch tone {
        case .attention: Color.sh.lanternText
        case .failed: AgentState.failed.textColor
        case .normal, .quiet: Color.sh.textTertiary
        }
    }

    var body: some View {
        let _ = SHRenderProbe.tick("ios.loop.row")
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(row.name).font(.sh(.ui, weight: selected ? .semibold : .medium))
                        .foregroundStyle(isOn ? sh.textPrimary : sh.textTertiary)
                    if !line.goalNow.isEmpty {
                        Text(line.goalNow).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(sh.textSecondary).lineLimit(1)
                    }
                    if let last = line.last {
                        Text(last).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Self.color(line.lastTone)).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(row.offline ? SHListMetrics.dimmedOpacity : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel([row.name, line.goalNow, line.last ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
            if row.abilities.toggle {
                Toggle(row.name, isOn: Binding(get: { isOn }, set: toggle))
                    .toggleStyle(.shTouchSwitch)
                    .labelsHidden()
                    .disabled(busy)
            }
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
        .background(selected ? sh.bgSelected : .clear)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
