import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// A Goal loop's detail (LoopPhone pushed from the list; LoopsPad's right column): its name and what
/// it waits on, its value now over the chart, the newest cycle's five steps, and the journal. The
/// iPhone lists the steps as rows; the iPad draws the strip and, while a Pick waits, the options
/// inline. Edit · Run now · Pick sit at the bottom (Edit · Journal · Build on iPad); Pause, Stop
/// cycle, Read now and Delete are in the ••• menu.
struct LoopDetailContent: View {
    let key: AutomationKey
    let pad: Bool
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    /// The iPad's inline pick: the option chosen before Build.
    @State private var chosenOption: String?
    /// The suggestion being dismissed, while its reason is asked for.
    @State private var dismissing: LoopSuggestionLine?
    @State private var reason = ""
    @State private var confirmingDelete = false
    @State private var review: AutomationDeliveryReview?
    /// The width the page can use: the detail column's, up to `automationDetailMaxWidth`.
    @State private var columnWidth = MobileLayout.automationDetailMaxWidth
    /// The strip's step names are one line each, so the width it needs grows with the text.
    @ScaledMetric(relativeTo: .callout) private var stripWidth = MobileLayout.automationDetailWideWidth

    /// The iPad's detail with room for the strip and the trend beside the value.
    private var wide: Bool { pad && columnWidth >= stripWidth }
    /// One edge for the iPad's bar, the page and the action bar.
    private var inset: CGFloat {
        pad && columnWidth >= MobileLayout.automationDetailWideWidth ? MobileLayout.settingsPadPageInset : MobileLayout.gutter
    }

    var body: some View {
        let store = AutomationsStore.of(hosts)
        if let row = store.model.row(key), let spec = store.saved(key)?.loop {
            // On an iPhone Duo's side bars there is no title slot: the title heads the page (ForgeIssueScreen does the same).
            VerticalBars { bars in content(row, spec: spec, record: store.visibleLoop(key), store: store, verticalBars: bars && !pad) }
                .deliveryReview($review, key: key, store: store)
        } else {
            SHEmptyState(Text("Loop gone"), message: "This loop is no longer on its host.") { EmptyView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(_ row: AutomationListRow, spec: LoopSpec, record: LoopRecord?, store: AutomationsStore,
                         verticalBars: Bool) -> some View {
        let line = LoopGoalLine.make(spec, record: record)
        let cycle = record?.latest
        return VStack(spacing: 0) {
            if pad {
                PadColumnBar(title: row.name, subtitle: line.last ?? "", subtitleColor: subtitleColor(line.lastTone), inset: inset) {
                    menu(row, spec: spec, cycle: cycle, store: store, inPadBar: true)
                        .glassEffect(.regular, in: Circle()).tint(Color.sh.textPrimary)
                }
            } else if verticalBars {
                title(row, line: line).frame(maxWidth: .infinity).padding(.vertical, SH.Space.s)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
                    if let failure = store.failure, !pad {
                        SHBanner(.failed, title: failure.message) {
                            Button("OK") { store.failure = nil }.buttonStyle(.shTouchPill)
                        }
                    }
                    if let problem = record?.problem {
                        SHBanner(.failed, title: "Part of this loop can't be read", message: problem, stacked: true) { EmptyView() }
                    }
                    if let metric = spec.metric { metricBlock(metric, spec: spec, record: record) } else { goalBlock(spec) }
                    if let cycle {
                        if wide {
                            padCycle(cycle, name: row.name, store: store)
                        } else {
                            phoneCycle(cycle, store: store)
                        }
                        if pad { padPick(cycle, name: row.name) }
                        suggestions(cycle, canEdit: row.abilities.edit, store: store)
                    } else if record != nil {
                        SettingsFootnote(LoopWords.noCycles)
                    } else {
                        Text("Reading the loop…").shText(.caption).shShimmer(active: true)
                    }
                    if !(pad && cycle?.phase == .picking) { journalBlock(record, unit: spec.metric?.unit ?? "") }
                    if let sources = store.triggerStatuses[key]?.sources, !sources.isEmpty { LoopSourcesBlock(sources: sources) }
                    if let reason = row.abilities.readOnlyReason { SettingsFootnote(reason) }
                }
                .padding(.horizontal, inset)
                .padding(.vertical, MobileLayout.gutter)
                .frame(maxWidth: pad ? MobileLayout.automationDetailMaxWidth : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: pad ? .leading : .center)
            }
            .refreshable { await store.refresh() }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columnWidth = min($0, MobileLayout.automationDetailMaxWidth) }
        .safeAreaInset(edge: .bottom) { actions(row, cycle: cycle, store: store) }
        .toolbar(removing: verticalBars ? .title : nil)
        // LoopPhone: the loop's own bar (Edit, Run now, Pick) stands in for the tab bar, but not where the tab bar sits at the side.
        .toolbar(pad || verticalBars ? .automatic : .hidden, for: .tabBar)
        .toolbar {
            if !pad, !verticalBars {
                ToolbarItem(placement: .principal) { title(row, line: line) }
            }
            if !pad {
                ToolbarItem(placement: .primaryAction) { menu(row, spec: spec, cycle: cycle, store: store) }
            }
        }
        .task(id: key) { await store.loadLoop(key) }
        .onChange(of: cycle?.id) {
            chosenOption = nil
            dismissing = nil
            reason = ""
        }
        .alert("Dismiss “\(dismissing?.title ?? "")”?", isPresented: Binding(get: { dismissing != nil }, set: { if !$0 { dismissing = nil } })) {
            TextField("Optional: why, so the loop doesn't suggest it again", text: $reason)
            Button("Dismiss") {
                if let suggestion = dismissing, let cycle {
                    let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                    store.sendLoopControl(key, .dismiss(cycleID: cycle.id, revision: cycle.revision, suggestionID: suggestion.id,
                                                        reason: why.isEmpty ? nil : why))
                }
                reason = ""
            }
            Button("Cancel", role: .cancel) { reason = "" }
        }
    }

    /// "Checkout latency" over "Pick waits on you, 1h" (LoopPhone's title).
    private func title(_ row: AutomationListRow, line: LoopGoalLine) -> some View {
        VStack(spacing: 0) {
            Text(row.name).font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
            if let last = line.last {
                Text(last).font(.sh(.caption)).foregroundStyle(subtitleColor(line.lastTone)).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func subtitleColor(_ tone: LoopTone) -> Color {
        switch tone {
        case .attention: Color.sh.lanternText
        case .failed: AgentState.failed.textColor
        case .normal, .quiet: Color.sh.textSecondary
        }
    }

    // MARK: The metric

    /// "412 ms" large, the target beside it, the chart with merged PRs ringed, and the goal under it.
    private func metricBlock(_ metric: LoopMetricSpec, spec: LoopSpec, record: LoopRecord?) -> some View {
        let sh = Color.sh
        let readings = record?.readings ?? []
        let values = LoopWords.values(readings)
        let trend = LoopWords.trend(readings, metric: metric)?.components(separatedBy: " · ").first
        return VStack(alignment: .leading, spacing: SH.Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                Text(values.last.map { LoopWords.number($0.value) } ?? "—")
                    .font(.shSans(MobileLayout.loopValueSize, .semibold))
                    .foregroundStyle(sh.textPrimary)
                    .monospacedDigit()
                Text(metric.unit).font(.shSans(MobileLayout.loopUnitSize)).foregroundStyle(sh.textSecondary)
                Spacer(minLength: SH.Space.m)
                Text(wide ? ["target \(LoopWords.number(metric.target))", trend].compactMap { $0 }.joined(separator: " · ") : LoopWords.target(metric))
                    .font(.sh(.caption)).foregroundStyle(sh.textTertiary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            LoopMetricChart(points: values.map { LoopChartPoint(x: $0.at, y: $0.value) }, target: metric.target,
                            marks: LoopWords.mergedPullRequests(record?.cycles ?? []).map { LoopChartMark(x: $0.at, label: "#\($0.number)") })
                .equatable()
                .frame(height: MobileLayout.loopChartHeight)
                .accessibilityLabel("Readings of \(spec.goal)")
            if !wide {
                Text([spec.goal, trend].compactMap { $0 }.joined(separator: " · "))
                    .font(.sh(.caption)).foregroundStyle(sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A loop with no metric: its goal in words.
    private func goalBlock(_ spec: LoopSpec) -> some View {
        Text(spec.goal).shText(.body).foregroundStyle(Color.sh.textPrimary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: The cycle

    /// LoopPhone: "Cycle 7" and when it started, over its five steps as rows.
    private func phoneCycle(_ cycle: LoopCycle, store: AutomationsStore) -> some View {
        VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            SettingsCaption("Cycle \(cycle.number)", tone: .loud) {
                Text(Self.startedClock(cycle)).font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.textSecondary)
            }
            SHListCard {
                ForEach(LoopStepLine.make(cycle)) { line in
                    stepRow(line, cycle: cycle, store: store)
                }
            }
        }
    }

    private func stepRow(_ line: LoopStepLine, cycle: LoopCycle, store: AutomationsStore) -> some View {
        let cell = line.cell
        let trailing: SettingsRow.Trailing = switch (line.word, cell.attention, cell.state) {
        case (let word?, true, _): .reason(word)
        case (let word?, _, .failed): .alert(word)
        case (let word?, _, _): .value(word)
        case (nil, _, _): .none
        }
        let row = SettingsRow(cell.title, subtitle: line.detail, trailing: trailing, chevron: cell.action != nil,
                              dimmed: cell.state == .later, wrapsText: cell.state == .failed)
        return VStack(alignment: .leading, spacing: SH.Space.s) {
            if let action = cell.action {
                Button { act(action, step: cell.step, cycle: cycle, store: store) } label: { row }
                    .buttonStyle(.shRow(radius: 0))
                    .accessibilityHint(cell.actionTitle ?? "")
            } else {
                row
            }
            if let owner = store.model.row(key), owner.abilities.edit {
                if cell.retryAfterConfirmation {
                    Button("Retry step…") {
                        act(.retry, step: cell.step, cycle: cycle, store: store)
                    }
                    .id("\(cycle.id):\(cycle.revision):\(cell.step.rawValue)")
                    .buttonStyle(.shTouchPill)
                    .disabled(store.busy.contains(key))
                }
                if let issue = cell.startupIssue, issue.settingsEngine != nil {
                    Text("Host: \(owner.hostName)").shText(.caption).foregroundStyle(Color.sh.textSecondary)
                    AutomationHarnessSettings(host: key.host, issue: issue)
                }
            }
        }
    }

    /// LoopsPad: "Cycle 7 · started 09:00" over the strip, then the steps that open something.
    @ViewBuilder
    private func padCycle(_ cycle: LoopCycle, name: String, store: AutomationsStore) -> some View {
        let cells = LoopWords.steps(cycle)
        VStack(alignment: .leading, spacing: SH.Space.l) {
            Text("Cycle \(cycle.number) · \(Self.startedClock(cycle).lowercased())")
                .font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
            LoopCycleSteps(cells.map { LoopStripStep($0, linked: false) }) { _ in }
            .accessibilityElement(children: .contain)
        }
        let steps = LoopStepLine.make(cycle).filter { $0.cell.action != nil || $0.cell.uncertainDelivery }
        // A Pick whose options can't be read keeps its row: there is nothing inline to choose.
        if !steps.isEmpty, LoopPickModel.make(loop: name, cycle: cycle) == nil || steps.contains(where: { $0.cell.uncertainDelivery }) {
            SHListCard {
                ForEach(steps) { line in stepRow(line, cycle: cycle, store: store) }
            }
        }
    }

    /// The iPad's waiting Pick: its options inline, for the bar's Build.
    @ViewBuilder
    private func padPick(_ cycle: LoopCycle, name: String) -> some View {
        if let pick = LoopPickModel.make(loop: name, cycle: cycle) {
            VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                SettingsCaption(pick.title)
                LoopPickOptions(pick: pick, selected: chosenOption ?? pick.preselected, summaries: false) { chosenOption = $0 }
            }
        }
    }

    /// The cycle's suggestions (LoopCycle), each with Explore or its options; a long press also dismisses one not solved yet.
    @ViewBuilder
    private func suggestions(_ cycle: LoopCycle, canEdit: Bool, store: AutomationsStore) -> some View {
        let lines = LoopSuggestionLine.make(cycle, canEdit: canEdit)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                SettingsCaption("Suggestions", tone: .loud, count: lines.count)
                SHListCard {
                    ForEach(lines) { line in
                        LoopSuggestionRow(line, act: line.action.map { action in { act(action, on: line, cycle: cycle, store: store) } },
                                          dismiss: line.canDismiss ? { dismissing = line } : nil)
                            .padding(.horizontal, MobileLayout.settingsRowInset)
                    }
                }
                .disabled(store.busy.contains(key))
                if lines.contains(where: \.canDismiss) { SettingsFootnote("Long-press a suggestion to dismiss it.") }
            }
        }
    }

    private func act(_ action: LoopSuggestionLine.Action, on line: LoopSuggestionLine, cycle: LoopCycle, store: AutomationsStore) {
        switch action {
        case .pick: navigator.present(.automations(.pick(host: key.host, automation: key.automation)))
        case .explore: store.sendLoopControl(key, .explore(cycleID: cycle.id, revision: cycle.revision, suggestionID: line.id))
        }
    }

    /// "Started 09:00", "Started yesterday 09:00".
    static func startedClock(_ cycle: LoopCycle) -> String {
        let words = LoopWords.started(cycle)
        return words.components(separatedBy: " · ").first?.replacingOccurrences(of: "Started today ", with: "Started ") ?? words
    }

    private func act(_ action: LoopStepCell.Action, step: LoopStep, cycle: LoopCycle, store: AutomationsStore) {
        switch action {
        case .openThread(let agent): navigator.open(.thread(AgentRef(host: key.host, agent: agent)))
        case .pick: navigator.present(.automations(.pick(host: key.host, automation: key.automation)))
        case .retry:
            store.requestDelivery(key, .retryStep(cycleID: cycle.id, revision: cycle.revision, step: step)) { review = $0 }
        }
    }

    // MARK: The journal

    /// The last cycle that ended and what it learned, else the newest entries; All opens every entry.
    private func journalBlock(_ record: LoopRecord?, unit: String) -> some View {
        let ended = record?.cycles.last { $0.phase.isEnded }.map { LoopCycleSummary.make($0, unit: unit) }
        let entries = ended == nil ? (record?.journal ?? []).prefix(MobileLayout.loopDetailEntries).map { LoopEntryLine.make($0) } : []
        return VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            SettingsCaption("Journal", tone: .loud) {
                Button("All") { openJournal() }
                    .buttonStyle(.settingsLink(.dim))
                    .accessibilityLabel("All journal entries")
            }
            if let ended {
                SHListCard {
                    Button { openJournal() } label: { SettingsRow("Cycle \(ended.id) · \(ended.title)", subtitle: ended.detail) }
                        .buttonStyle(.shRow(radius: 0))
                }
            } else if entries.isEmpty {
                SettingsFootnote(LoopWords.noEntries)
            } else {
                SHListCard {
                    ForEach(entries) { entry in
                        Button { openJournal() } label: {
                            SettingsRow(entry.title, subtitle: entry.detail, trailing: .value(entry.time ?? entry.day))
                        }
                        .buttonStyle(.shRow(radius: 0))
                    }
                }
            }
        }
    }

    private func openJournal() {
        navigator.open(.automations(.journal(host: key.host, automation: key.automation)))
    }

    // MARK: Actions

    /// Edit · Run now · Pick (LoopPhone); Edit · Journal · Build B on iPad while a Pick waits.
    private func actions(_ row: AutomationListRow, cycle: LoopCycle?, store: AutomationsStore) -> some View {
        let busy = store.busy.contains(key)
        let picking = cycle?.phase == .picking
        let pick = LoopPickModel.make(loop: row.name, cycle: cycle)
        let chosen = (pick?.options.first { $0.id == (chosenOption ?? pick?.preselected) })
        return AutomationActionBar {
            Button("Edit") { navigator.present(.automations(.edit(host: key.host, automation: key.automation))) }
                .disabled(!row.abilities.edit)
            if pad {
                Button("Journal") { openJournal() }
            } else {
                Button("Run now") { store.requestDelivery(key, .run) { review = $0 } }.disabled(!row.abilities.run || busy)
            }
            if picking, pad, let cycle, let chosen {
                primary("Build \(chosen.letter)") {
                    Task {
                        do { try await store.pick(key, cycle: cycle, optionID: chosen.id, text: nil) } catch {
                            store.failure = .init(message: (error as? LoopControlFailure)?.message ?? String(describing: error))
                        }
                    }
                }
                .disabled(busy)
            } else if picking {
                primary("Pick") { navigator.present(.automations(.pick(host: key.host, automation: key.automation))) }
            } else if pad {
                primary("Run now") { store.requestDelivery(key, .run) { review = $0 } }.disabled(!row.abilities.run || busy)
            }
        }
        .frame(maxWidth: pad ? MobileLayout.automationDetailMaxWidth - 2 * inset : .infinity)
        .frame(maxWidth: .infinity, alignment: pad ? .leading : .center)
        .padding(.horizontal, inset)
        .padding(.bottom, SH.Space.m)
        .floatingBarFade()
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.sh(.ui, weight: .semibold)) }
    }

    /// •••: Pause or Resume, Stop cycle, Read now, Journal, Delete.
    private func menu(_ row: AutomationListRow, spec: LoopSpec, cycle: LoopCycle?, store: AutomationsStore,
                      inPadBar: Bool = false) -> some View {
        let paused = store.triggerStatuses[key].map { $0.state == .paused }
        let busy = store.busy.contains(key)
        return Menu {
            // Two fixed items rather than one whose symbol follows the state (DesignRules › symbol-rename-under-animation).
            if paused == true {
                Button("Resume", systemImage: "play") { store.resume(key) }
                    .disabled(!row.abilities.triggers || busy)
            } else if paused == false {
                Button("Pause", systemImage: "pause") { store.pause(key) }
                    .disabled(!row.abilities.triggers || busy)
            }
            if let cycle, !cycle.phase.isEnded {
                Button("Stop Cycle \(cycle.number)", systemImage: "stop") {
                    store.sendLoopControl(key, .stopCycle(cycleID: cycle.id, revision: cycle.revision))
                }
                .disabled(!row.abilities.edit || busy)
            }
            if spec.metric != nil {
                Button("Read Now", systemImage: SHGlyph.resync.symbolName) { store.sendLoopControl(key, .readNow) }
                    .disabled(busy)
            }
            Button("Journal", systemImage: SHGlyph.journal.symbolName) { openJournal() }
            Button("Delete Loop", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                .disabled(!row.abilities.edit)
        } label: {
            if inPadBar {
                AutomationBarGlyph(systemImage: "ellipsis")
            } else {
                Image(systemName: "ellipsis")
                    .shTouchTarget(height: SH.Height.controlS, width: SH.Height.controlS)
                    .tint(Color.sh.textPrimary)
            }
        }
        .accessibilityLabel("More for \(row.name)")
        .confirmationDialog("Delete \(row.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Loop", role: .destructive) {
                let detail = MobileRoute.automations(.detail(host: key.host, automation: key.automation))
                store.delete(key) { navigator.close(detail) }
            }
        } message: {
            Text("It stops its cycle and is removed from \(row.hostName), with its journal.")
        }
    }
}
