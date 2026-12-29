import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// The loop page's measures (LoopCycle, LoopJournal).
enum LoopPageMetrics {
    /// The Journal, Lessons and Guardrails column beside the cycle.
    static let sideWidth: CGFloat = 340
    static let columnGap: CGFloat = 28
    static let sectionGap: CGFloat = 28
    static let factLabel: CGFloat = 116
}

/// What the loop page's controls do. Each names the loop; a cycle control carries the cycle the
/// page showed, so the host can refuse one that moved on.
struct LoopPageActions {
    var edit: () -> Void = {}
    var run: () -> Void = {}
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    var openThread: (AgentID) -> Void = { _ in }
    var openRun: (FleetRef) -> Void = { _ in }
    var openURL: (URL) -> Void = { _ in }
    var pick: () -> Void = {}
    var send: (RemoteAutomationRequest) -> Void = { _ in }
    /// Show older entries: the journal's next page.
    var olderEntries: () -> Void = {}
    var harnessSettings: (AgentEngine) -> Void = { _ in }
}

/// A Goal loop's page (LoopCycle, LoopJournal): its name and the Cycle, Journal and Runs tabs,
/// with Edit, Run now and Pause. Cycle shows the goal, the metric and its chart, the newest cycle's
/// steps and suggestions, and beside them the journal's pinned notes, the last cycles and the
/// guardrails. Journal shows the full chart, every entry and the lessons each step reads.
struct LoopPage: View {
    let model: LoopPageModel
    let runs: AutomationsPageDetail?
    @Binding var tab: LoopPageTab
    let actions: LoopPageActions
    var chrome = PageHeaderChrome()

    @State private var range: LoopPageModel.Range = .sixtyDays
    @State private var filter: LoopJournalFilter = .all
    @State private var note = ""
    @State private var addingNote = false
    @State private var dismissing: LoopSuggestionLine?
    @State private var reason = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            if let problem = model.problem {
                SHBanner(.failed, title: "Part of this loop can't be read", message: problem) { EmptyView() }
                    .padding(.horizontal, SHDesignsHomeMetrics.inset)
                    .padding(.top, SH.Space.m)
            }
            switch tab {
            case .cycle: columns { cycle } side: { cycleSide }
            case .journal: columns { journal } side: { journalSide }
            case .runs: runsList
            }
        }
        .padding([.top, .trailing, .bottom], AppLayout.toolbarTop)
        .background(Color.sh.bgWindow)
        .alert("Add a note", isPresented: $addingNote) {
            TextField("Note", text: $note, prompt: Text("Don't touch the payment SDK until Q1"))
            Button("Add") {
                actions.send(.addNote(text: note))
                note = ""
            }
            Button("Cancel", role: .cancel) { note = "" }
        } message: {
            Text("Every step of this loop reads it in its journal.")
        }
        // The suggestion and the reason typed for it belong to the cycle they were read in.
        .onChange(of: model.cycle?.id) {
            dismissing = nil
            reason = ""
        }
        .alert("Dismiss “\(dismissing?.title ?? "")”?", isPresented: Binding(get: { dismissing != nil }, set: { if !$0 { dismissing = nil } })) {
            TextField("Why", text: $reason, prompt: Text("Optional: why, so the loop doesn't suggest it again"))
            Button("Dismiss") {
                if let suggestion = dismissing, let cycle = model.cycle {
                    let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                    actions.send(.dismiss(cycleID: cycle.id, revision: cycle.revision, suggestionID: suggestion.id,
                                          reason: why.isEmpty ? nil : why))
                }
                reason = ""
            }
            Button("Cancel", role: .cancel) { reason = "" }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: SHDesignsHomeMetrics.barGap) {
            if let sidebar = chrome.showSidebar {
                Button(action: sidebar) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.shIcon)
                    .accessibilityLabel("Show sidebar")
                    .padding(.trailing, SH.Space.l)
            }
            Text(model.name)
                .font(.sh(.headline))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            SHSegmentedPicker("Loop", selection: $tab,
                              options: [(.cycle, "Cycle"), (.journal, "Journal"), (.runs, model.runCount > 0 ? "Runs \(model.runCount)" : "Runs")])
                .fixedSize()
                .padding(.leading, SH.Space.l)
            Spacer(minLength: SH.Space.l)
            SHToolbarCapsule {
                Button("Edit", action: actions.edit).buttonStyle(.shBar).disabled(!model.canEdit)
                SHBarDivider()
                Button("Run now", action: actions.run).buttonStyle(.shBar).disabled(!model.canRun)
                    .help("Starts a cycle now, outside its triggers")
                if let paused = model.paused {
                    SHBarDivider()
                    Button(paused ? "Resume" : "Pause", action: paused ? actions.resume : actions.pause)
                        .buttonStyle(.shBar).disabled(!model.canEdit)
                }
            }
        }
        .padding(.leading, (chrome.showSidebar == nil ? SHToolbarMetrics.leadingPadding : SH.Space.xxl) + chrome.leadingInset)
        .padding(.trailing, SHToolbarMetrics.trailingPadding)
        .frame(height: SHToolbarMetrics.height)
        .frame(maxWidth: .infinity)
        .background(Color.sh.bgWindow)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }

    private func columns<Main: View, Side: View>(@ViewBuilder _ main: () -> Main, @ViewBuilder side: () -> Side) -> some View {
        ScrollView {
            HStack(alignment: .top, spacing: LoopPageMetrics.columnGap) {
                VStack(alignment: .leading, spacing: 0) { main() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) { side() }
                    .frame(width: LoopPageMetrics.sideWidth, alignment: .leading)
            }
            .padding(.leading, SHDesignsHomeMetrics.inset)
            .padding(.trailing, SH.Space.xl)
            .padding(.vertical, SH.Space.xl)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: Cycle

    @ViewBuilder private var cycle: some View {
        HStack(alignment: .top, spacing: SH.Space.xl) {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text("Goal").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                Text(model.goal).font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = model.metricLine {
                    Text(line).font(.shMono(SHTextStyle.mono.size)).foregroundStyle(Color.sh.textSecondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.metricLine != nil {
                VStack(alignment: .trailing, spacing: SH.Space.xs) {
                    value
                    if let trend = model.trend { Text(trend).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary) }
                }
            }
        }
        if !model.points.isEmpty {
            LoopMetricChart(points: model.points, target: model.targetValue, targetLabel: model.targetLabel, marks: model.marks)
                .equatable()
                .frame(height: SHLoopMetrics.chartHeight)
                .padding(.top, SH.Space.l)
        }
        if let cycle = model.cycle {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Text("Cycle \(cycle.number)").font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                if let started = model.cycleStarted { Text(started).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary) }
                Spacer(minLength: SH.Space.m)
                if model.canStop {
                    Button("Stop cycle") { actions.send(.stopCycle(cycleID: cycle.id, revision: cycle.revision)) }
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                        .help("Stops its step threads and ends the cycle")
                }
            }
            .padding(.top, LoopPageMetrics.sectionGap)
            .padding(.bottom, SH.Space.l)
            LoopCycleSteps(model.steps.map { LoopStripStep($0) }) { index in act(model.steps[index], cycle: cycle) }
            if model.canEdit {
                ForEach(model.steps) { step in
                    if step.retryAfterConfirmation {
                        Button("Retry \(step.title)…") {
                            actions.send(.retryStep(cycleID: cycle.id, revision: cycle.revision, step: step.step))
                        }
                        .id("\(cycle.id):\(cycle.revision):\(step.step.rawValue)")
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                    }
                    if let engine = step.startupIssue?.settingsEngine {
                        Button("\(step.title): \(HarnessModelPicker.name(of: engine)) settings") {
                            actions.harnessSettings(engine)
                        }
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                    }
                }
            }
            if !model.suggestions.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    Text("Suggestions").font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                    Text("\(model.suggestions.count)").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                }
                .padding(.top, LoopPageMetrics.sectionGap)
                .padding(.bottom, SH.Space.s)
                ForEach(model.suggestions) { suggestion in
                    Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
                    LoopSuggestionRow(suggestion, act: suggestion.action.map { action in { act(action, suggestion: suggestion, cycle: cycle) } },
                                      dismiss: suggestion.canDismiss ? { dismissing = suggestion } : nil)
                }
            }
        } else {
            Text(LoopWords.noCycles)
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textTertiary)
                .padding(.top, LoopPageMetrics.sectionGap)
        }
    }

    private var value: some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.xs) {
            Text(model.value ?? "—").font(.shSans(SHLoopMetrics.valueSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
            if let unit = model.unit, model.value != nil {
                Text(unit).font(.shSans(SHLoopMetrics.valueUnitSize)).foregroundStyle(Color.sh.textSecondary)
            }
        }
    }

    private func act(_ cell: LoopStepCell, cycle: LoopCycle) {
        switch cell.action {
        case .openThread(let agent)?: actions.openThread(agent)
        case .pick?: actions.pick()
        case .retry?: actions.send(.retryStep(cycleID: cycle.id, revision: cycle.revision, step: cell.step))
        case nil: break
        }
    }

    private func act(_ action: LoopSuggestionLine.Action, suggestion: LoopSuggestionLine, cycle: LoopCycle) {
        switch action {
        case .pick: actions.pick()
        case .explore: actions.send(.explore(cycleID: cycle.id, revision: cycle.revision, suggestionID: suggestion.id))
        }
    }

    @ViewBuilder private var cycleSide: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Journal").font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
            Spacer()
            Button("Add note") { addingNote = true }
                .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                .disabled(!model.canEdit)
        }
        .padding(.bottom, SH.Space.m)
        ForEach(model.pinned) { pinned in
            LoopLessonCard(caption: pinned.caption, text: pinned.text)
                .contextMenu {
                    Button("Unpin") { actions.send(.pinEntry(id: pinned.id, pinned: false)) }
                    Button("Delete Note", role: .destructive) { actions.send(.deleteEntry(id: pinned.id)) }
                }
                .padding(.bottom, SH.Space.m)
        }
        ForEach(model.recentCycles) { summary in
            Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
            LoopJournalRow(leading: "Cycle \(summary.id)", title: summary.title, detail: summary.detail, leadingWidth: SHLoopMetrics.cycleColumn)
        }
        if model.pinned.isEmpty, model.recentCycles.isEmpty {
            Text("Nothing yet. Each cycle's outcome and lesson land here, and every step reads them.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        facts("Guardrails", model.guardrails).padding(.top, LoopPageMetrics.sectionGap)
        if !model.sources.isEmpty { facts("Sources", model.sources).padding(.top, LoopPageMetrics.sectionGap) }
    }

    private func facts(_ title: String, _ facts: [LoopPageModel.Fact]) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Text(title).font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                .accessibilityAddTraits(.isHeader)
            ForEach(facts) { fact in
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                    Text(fact.label).foregroundStyle(Color.sh.textSecondary).frame(width: LoopPageMetrics.factLabel, alignment: .leading)
                    Text(fact.value).foregroundStyle(fact.failing ? Color.sh.failed : Color.sh.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.sh(.ui, weight: .regular))
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: Journal

    @ViewBuilder private var journal: some View {
        if model.metricLine != nil {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Text(model.goal).font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: SH.Space.m)
                choices(LoopPageModel.Range.allCases, selection: $range) { $0.title }
            }
            let points = model.points(range, now: Date())
            LoopMetricChart(points: points, target: model.targetValue, targetLabel: model.targetLabel, marks: model.marks, grid: true,
                            axis: LoopPageModel.axis(points))
                .equatable()
                .frame(height: SHLoopMetrics.fullChartHeight)
                .padding(.top, SH.Space.l)
        }
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
            Text("Entries").font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
            Text("\(model.entries.count) · newest first").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
            Spacer(minLength: SH.Space.m)
            choices(LoopJournalFilter.allCases, selection: $filter) { $0.title }
        }
        .padding(.top, model.metricLine == nil ? 0 : LoopPageMetrics.sectionGap)
        .padding(.bottom, SH.Space.s)
        let entries = model.entries(filter)
        if entries.isEmpty {
            Text(filter == .all ? LoopWords.noEntries : "No \(filter.title.lowercased()) yet.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary).padding(.top, SH.Space.m)
        }
        ForEach(entries) { entry in
            Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
            LoopJournalRow(leading: entry.day, leadingDetail: entry.time, title: entry.title, detail: entry.detail, pinned: entry.pinned,
                           pin: model.canEdit ? { actions.send(.pinEntry(id: entry.id, pinned: !entry.pinned)) } : nil,
                           delete: model.canEdit ? { actions.send(.deleteEntry(id: entry.id)) } : nil)
        }
        if model.entriesHaveMore {
            Button("Show older entries", action: actions.olderEntries)
                .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                .padding(.top, SH.Space.m)
        }
    }

    @ViewBuilder private var journalSide: some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
            Text("Lessons").font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
            Text("in every step's prompt").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
        }
        .padding(.bottom, SH.Space.m)
        if model.lessons.isEmpty {
            Text("Reflect writes a lesson after each merged or closed PR. Pin a note to add your own.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(model.lessons) { lesson in
            LoopLessonCard(caption: lesson.caption, text: lesson.text).padding(.bottom, SH.Space.m)
        }
        facts("This loop's record", model.record).padding(.top, LoopPageMetrics.sectionGap)
        Text("Readings are kept hourly for 30 days, then one a day.")
            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
            .padding(.top, SH.Space.l)
    }

    /// The journal's quiet choices (7 days · 60 days · All; All · Lessons · Picks · Readings): the
    /// chosen one on the selected fill.
    private func choices<Value: Hashable>(_ values: [Value], selection: Binding<Value>, title: @escaping (Value) -> String) -> some View {
        HStack(spacing: SH.Space.xs) {
            ForEach(values, id: \.self) { value in
                let on = selection.wrappedValue == value
                Button(title(value)) { selection.wrappedValue = value }
                    .buttonStyle(.shLink(color: on ? Color.sh.textPrimary : Color.sh.textSecondary, font: .sh(.ui, weight: on ? .medium : .regular)))
                    .padding(.horizontal, SH.Space.m)
                    .padding(.vertical, SH.Space.xs)
                    .background(on ? Color.sh.bgSelected : Color.clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                    .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    // MARK: Runs

    private var runsList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let note = runs?.runsNote {
                    Text(note).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                }
                ForEach(model.deliveryHistory) { attempt in
                    SHBanner(.failed, title: attempt.title, message: attempt.message) {
                        Button("Open original thread") {
                            if let agent = attempt.agent { actions.openThread(agent) }
                        }
                        .disabled(attempt.agent == nil)
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                    }
                }
                ForEach(runs?.runs ?? []) { run in
                    SHAutomationInboxRun(run.trigger ?? "Run now", started: run.started, word: run.word, state: run.state,
                                         duration: run.duration, unread: run.unread, failure: run.failure,
                                         open: run.thread.map { thread in { actions.openRun(thread) } },
                                         openPullRequest: run.pullRequest.map { url in { actions.openURL(url) } })
                }
            }
            .padding(.leading, SHDesignsHomeMetrics.inset)
            .padding(.trailing, SH.Space.xl)
            .padding(.vertical, SH.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
