import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Only open a settings page that targets the Mac that owns the run.
struct AutomationHarnessSettings: View {
    let host: UUID
    let issue: AutomationStartupIssue
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let settings = SettingsStore.of(hosts)
        if let engine = issue.settingsEngine, let route = issue.mobileRoute(hostID: host, hosts: settings.hosts) {
            Button("\(HarnessModelPicker.name(of: engine)) settings") {
                guard issue.mobileRoute(hostID: host, hosts: settings.hosts) == route else { return }
                navigator.open(.settings(route))
            }
            .buttonStyle(.shTouchPill)
        }
    }
}

/// One automation on its own (iPhone, pushed from the list).
struct AutomationDetailScreen: View {
    let key: AutomationKey
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = AutomationsStore.of(hosts)
        Group {
            // A Goal loop's detail (LoopPhone).
            if store.isGoalLoop(key) {
                LoopDetailContent(key: key, pad: false)
            } else {
                AutomationDetailContent(key: key, pad: false)
            }
        }
            .background(Color.sh.bgWindow)
            .task { await store.watch() }
            .navigationTitle(store.details[key]?.row.name ?? "Loop")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// An automation's detail (iPadAutomations' right column, MobileAutomations' pushed screen):
/// its switch and facts, the prompt, the chart of its latest runs, the last run, and every run
/// the host kept, each opening as its thread while that thread exists. Edit and Run now (or
/// Stop while a run is live) sit at the bottom; Delete is in the ••• menu.
struct AutomationDetailContent: View {
    let key: AutomationKey
    let pad: Bool
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The iPad's detail column is under `automationDetailWideWidth`.
    @State private var narrow = false
    @State private var review: AutomationDeliveryReview?

    /// One edge for the iPad's bar, the page and the action bar.
    private var inset: CGFloat { pad && !narrow ? MobileLayout.settingsPadPageInset : MobileLayout.gutter }

    var body: some View {
        let store = AutomationsStore.of(hosts)
        if let detail = store.details[key] {
            // Pushed beside the sidebar on iPhone Duo, where the screen starts at the top edge (`DuoTopEdge`), the name heads
            // the page as a Goal loop's does; the bar's title would lie over it.
            VerticalBars { bars in content(detail, store: store, headed: bars && !pad && sizeClass == .regular) }
                .deliveryReview($review, key: key, store: store)
        } else {
            SHEmptyState(Text("Loop gone"), message: "This loop is no longer on its host.") { EmptyView() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(_ detail: AutomationDetail, store: AutomationsStore, headed: Bool) -> some View {
        let row = detail.row
        let busy = store.busy.contains(key)
        return VStack(spacing: 0) {
            if pad {
                header(row, store: store)
            } else if headed {
                Text(row.name).font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                    .padding(.horizontal, MobileLayout.gutter)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, SH.Space.s)
                    .accessibilityAddTraits(.isHeader)
            }
            ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.blockSpacing) {
                if let failure = store.failure, !pad {
                    SHBanner(.failed, title: failure.message) {
                        Button("OK") { store.failure = nil }.buttonStyle(.shTouchPill)
                    }
                }
                if let original = detail.runs.first(where: \.uncertainDelivery) {
                    Button("Open original thread") {
                        if let agent = original.agent { open(run: original, agent: agent) }
                    }
                    .disabled(original.agent == nil)
                    .buttonStyle(.shTouchPill)
                }
                if let issue = detail.startupIssue {
                    SHBanner(.failed, title: "Can't start on \(row.hostName)", message: issue.message, stacked: true) {
                        if row.abilities.edit, issue.settingsEngine != nil {
                            AutomationHarnessSettings(host: key.host, issue: issue)
                        }
                    }
                }
                if let trigger = detail.trigger {
                    // The inbox first: how the trigger stands, what waits, what ran; then its settings.
                    triggerBanner(trigger, row: row)
                    triggerHead(trigger, row: row, busy: busy, store: store)
                    if let note = store.zoneNotes[key.host], trigger.next != nil || trigger.checked != nil {
                        SettingsFootnote(note)
                    }
                    if !trigger.pending.isEmpty { pending(trigger, row: row, busy: busy, store: store) }
                    runs(detail)
                    triggerSettings(trigger, row: row)
                } else {
                let on = store.isOn(row)
                AutomationOnCard(title: on ? "On" : "Off", isOn: on,
                                 caption: on ? "Runs when Shepherd starts on \(row.hostName)" : "Runs only when you run it",
                                 toggle: row.abilities.toggle && !busy ? { store.setEnabled(key, $0) } : nil)
                VStack(spacing: 0) {
                    AutomationFactRow("Status") {
                        AutomationFactText(row.status)
                            .foregroundStyle(row.tone == .stopped || row.tone == .off ? Color.sh.textPrimary : AgentState(row.tone).textColor)
                    }
                    AutomationFactRow("Runs on", value: "\(row.hostName) · a new thread each run", mono: true)
                    AutomationFactRow("Folder", value: row.cwd, mono: true)
                }
                }
                AutomationPromptCard(row.prompt)
                if detail.trigger == nil { runs(detail) }
                if let reason = row.abilities.readOnlyReason {
                    SettingsFootnote(reason)
                }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, MobileLayout.gutter)
            .frame(maxWidth: pad ? MobileLayout.automationDetailMaxWidth : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: pad ? .leading : .center)
            }
            .refreshable { await store.refresh() }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { narrow = $0 < MobileLayout.automationDetailWideWidth }
        .safeAreaInset(edge: .bottom) { actions(detail, busy: busy, store: store) }
        .toolbar(removing: headed ? .title : nil)
        .toolbar {
            if !pad {
                ToolbarItem(placement: .primaryAction) { menu(row, store: store) }
            }
        }
    }

    /// Whether `kind` is being asked about here, for a confirmation dialog anchored on the
    /// control that asks (a popover's arrow points at it on iPad and wide iPhones).
    private func confirming(_ kind: AutomationsStore.Confirmation.Kind) -> Binding<Bool> {
        let asked = AutomationsStore.Confirmation(key: key, kind: kind)
        let window = navigator.loopWindow
        return Binding(get: { window.confirming == asked },
                       set: { if $0 { window.confirming = asked } else if window.confirming == asked { window.confirming = nil } })
    }

    /// iPad: the name over when it runs and where, and the ••• menu (iPadAutomations' detail bar).
    private func header(_ row: AutomationListRow, store: AutomationsStore) -> some View {
        PadColumnBar(title: row.name, subtitle: [row.when, row.hostTag ?? row.place].joined(separator: " · "),
                     inset: inset) {
            menu(row, store: store, inPadBar: true).glassEffect(.regular, in: Circle()).tint(Color.sh.textPrimary)
        }
    }

    private func menu(_ row: AutomationListRow, store: AutomationsStore, inPadBar: Bool = false) -> some View {
        Menu {
            if let run = row.run {
                Button("Open Run", systemImage: "text.bubble") { navigator.open(.thread(AgentRef(host: run.host, agent: run.agent))) }
            }
            Button("Edit", systemImage: "pencil") { edit() }.disabled(!row.abilities.edit)
            Button("Delete Loop", systemImage: "trash", role: .destructive) { navigator.loopWindow.confirming = .init(key: key, kind: .delete) }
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
        .confirmationDialog("Delete \(row.name)?", isPresented: confirming(.delete), titleVisibility: .visible) {
            Button("Delete Loop", role: .destructive) {
                // The iPhone's detail closes once the host has removed it; the list stays.
                let detail = MobileRoute.automations(.detail(host: key.host, automation: key.automation))
                store.delete(key) { navigator.close(detail) }
            }
        } message: {
            Text("It stops its run and is removed from \(row.hostName). Its runs are forgotten.")
        }
    }

    @ViewBuilder
    private func runs(_ detail: AutomationDetail) -> some View {
        if let problem = detail.runsProblem {
            SHBanner(.failed, title: "Run history is damaged", message: problem) { EmptyView() }
        } else if !detail.runsKnown {
            if detail.row.abilities.readOnlyReason == nil {
                HStack(spacing: SH.Space.s) {
                    Text("Reading runs…").shText(.caption).shShimmer(active: true)
                }
            }
        } else if detail.runs.isEmpty {
            Text("No runs yet. Run now starts one.").shText(.caption).foregroundStyle(Color.sh.textTertiary)
        } else {
            let bars = SHRunBars(detail.bars.map { SHRunBars.Bar(id: $0.id.uuidString, height: $0.height, state: AgentState($0.tone), label: $0.label) },
                                 first: detail.chartStart, summary: detail.chartSummary, last: detail.chartEnd)
            if pad {
                // iPadAutomations: the bars on the page, then the last run as a card.
                bars
                if let last = detail.lastRun { lastRunCard(last) }
            } else {
                bars
                    .padding(SH.Space.l)
                    .shCard(radius: MobileLayout.settingsCardRadius, lift: true)
            }
            if !pad, let last = detail.lastRun {
                VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                    SettingsCaption("Last run")
                    SHListCard { runRow(last) }
                }
            }
            VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                SettingsCaption("Runs", count: detail.runs.count)
                SHListCard {
                    if detail.trigger != nil {
                        ForEach(detail.runs) { run in
                            AutomationInboxRunRow(run: run, open: run.agent.map { agent in { open(run: run, agent: agent) } })
                                .equatable()
                        }
                    } else {
                        ForEach(detail.runs) { run in runRow(run) }
                    }
                }
            }
        }
    }

    /// iPadAutomations' last-run card: its glyph, "Today 02:00 · finished in 43s", and Open thread.
    private func lastRunCard(_ run: AutomationRunRow) -> some View {
        let sh = Color.sh
        let state = AgentState(run.tone)
        return HStack(spacing: SH.Space.m) {
            SHStateGlyph(state)
            Text([run.started, run.duration.map { "\(run.word) in \($0)" } ?? run.word].joined(separator: " · "))
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(sh.textPrimary)
                .lineLimit(1)
            Spacer(minLength: SH.Space.s)
            if let agent = run.agent {
                Button("Open thread") { navigator.open(.thread(AgentRef(host: agent.host, agent: agent.agent))) }
                    .buttonStyle(.settingsLink)
                    .shTouchTarget(height: SH.Height.controlL)
            }
        }
        .padding(.horizontal, SH.Space.l + SH.Space.xxs)
        .padding(.vertical, SH.Space.l)
        .shCard(radius: MobileLayout.settingsCardRadius, lift: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Last run, \(run.started), \(run.word)\(run.duration.map { " in \($0)" } ?? "")")
    }

    private func runRow(_ run: AutomationRunRow) -> some View {
        AutomationRunLine(run: run, open: run.agent.map { agent in { navigator.open(.thread(AgentRef(host: agent.host, agent: agent.agent))) } })
    }

    /// Opens a run's thread and clears its unread dot.
    private func open(run: AutomationRunRow, agent: FleetRef) {
        if run.unread { AutomationsStore.of(hosts).markRead(key, runID: run.id) }
        navigator.open(.thread(AgentRef(host: agent.host, agent: agent.agent)))
    }

    // MARK: Triggered

    /// Why the trigger is paused or retrying (Resume is in the footer).
    @ViewBuilder
    private func triggerBanner(_ trigger: AutomationTriggerDetail, row: AutomationListRow) -> some View {
        if trigger.storageDamaged {
            SHBanner(.failed, title: "Trigger state is damaged", message: trigger.state?.reason) { EmptyView() }
        } else if let state = trigger.state, row.enabled, let reason = state.reason {
            SHBanner(state.tone == .failed ? .failed : .attention, title: "\(state.word): \(reason)",
                     message: trigger.retry.map { "Checks again \($0)." } ?? (state.paused ? "Resume checks again now." : nil)) { EmptyView() }
        }
    }

    /// The switch, what fires it and how it stands.
    private func triggerHead(_ trigger: AutomationTriggerDetail, row: AutomationListRow, busy: Bool, store: AutomationsStore) -> some View {
        VStack(spacing: 0) {
            AutomationOnCard(title: "On", isOn: store.isOn(row), caption: store.isOn(row) ? "Its trigger starts runs" : "Nothing fires until it's on",
                             toggle: row.abilities.toggle && !busy ? { store.setEnabled(key, $0) } : nil)
                .padding(.bottom, SH.Space.s)
            AutomationFactRow("Trigger", value: trigger.summary)
            AutomationFactRow("Status") {
                if let state = trigger.state {
                    AutomationFactText(state.word)
                        .foregroundStyle(state.tone == .stopped || state.tone == .off ? Color.sh.textPrimary : AgentState(state.tone).textColor)
                } else if row.abilities.triggers {
                    AutomationFactText("Reading…").foregroundStyle(Color.sh.textTertiary)
                } else {
                    AutomationFactText(row.status)
                }
            }
            if let next = trigger.next { AutomationFactRow("Next run", value: next, mono: true) }
            if let checked = trigger.checked { AutomationFactRow("Checked", value: checked, mono: true) }
            if let today = trigger.today { AutomationFactRow("Today", value: today) }
        }
    }

    /// Where and how its runs go.
    private func triggerSettings(_ trigger: AutomationTriggerDetail, row: AutomationListRow) -> some View {
        VStack(spacing: 0) {
            AutomationFactRow("Runs on", value: trigger.runsOn, mono: true)
            AutomationFactRow("Folder", value: row.cwd, mono: true)
            if let workspace = trigger.workspace { AutomationFactRow("Works in", value: workspace) }
            if let gate = trigger.gate {
                AutomationFactRow("Who can trigger") {
                    AutomationFactText(gate)
                        .foregroundStyle(trigger.gateWarning == nil ? Color.sh.textPrimary : Color.sh.lanternText)
                }
            }
            AutomationFactRow("Limits", value: trigger.limits)
            let model = AutomationTriggerText.model(row.settings, names: ModelNames.shared.lookup)
            AutomationFactRow("Model", value: model, mono: model != "Default")
        }
    }

    /// Events waiting for a free slot: Run now (past the limits) or Dismiss each.
    private func pending(_ trigger: AutomationTriggerDetail, row: AutomationListRow, busy: Bool, store: AutomationsStore) -> some View {
        VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            SettingsCaption("Waiting", count: trigger.pending.count)
            SHListCard {
                ForEach(trigger.pending) { event in
                    AutomationPendingRowView(event: event, enabled: row.abilities.triggers && !busy,
                                             run: { store.requestDelivery(key, .runEvent(eventID: event.id)) { review = $0 } },
                                             dismiss: { store.dismissEvent(key, eventID: event.id) })
                        .equatable()
                        }
            }
            SettingsFootnote("Run now starts one past today's limit.")
        }
    }

    /// Edit and Run now (with Open run while the last run's thread is there; running again
    /// replaces it), or Stop and Open run while a run is live (the boards' footer). A triggered
    /// automation's runs are each their own thread: Edit, Pause or Resume, and Run now.
    private func actions(_ detail: AutomationDetail, busy: Bool, store: AutomationsStore) -> some View {
        let row = detail.row
        let trigger = detail.trigger
        let editTitle = detail.startupIssue?.editTitle
        return AutomationActionBar {
            Button(trigger == nil ? "Edit" : editTitle ?? "Edit") { edit() }
                .disabled(!row.abilities.edit)
            if let trigger {
                if row.enabled, !trigger.storageDamaged, let state = trigger.state, state.tone != .off {
                    Button(state.paused ? "Resume" : "Pause") { state.paused ? store.resume(key) : store.pause(key) }
                        .disabled(!row.abilities.triggers || busy)
                }
            }
            if trigger == nil, row.live, let run = row.run {
                Button("Stop") { navigator.loopWindow.confirming = .init(key: key, kind: .stop) }
                    .disabled(!row.abilities.stop || busy)
                    .confirmationDialog("Stop the run?", isPresented: confirming(.stop), titleVisibility: .visible) {
                        Button("Stop Run", role: .destructive) { store.stop(key) }
                    } message: {
                        Text("Its thread on \(row.hostName) is deleted. The loop stays.")
                    }
                primary("Open run") { navigator.open(.thread(AgentRef(host: run.host, agent: run.agent))) }
            } else if detail.runs.contains(where: \.uncertainDelivery) {
                Button("Run now…") { store.requestDelivery(key, .run) { review = $0 } }
                    .disabled(!row.abilities.run || busy)
            } else {
                if let run = row.run {
                    Button("Open run") { navigator.open(.thread(AgentRef(host: run.host, agent: run.agent))) }
                }
                primary("Run now") { store.requestDelivery(key, .run) { review = $0 } }
                    .disabled(!row.abilities.run || busy)
            }
        }
        .frame(maxWidth: pad ? MobileLayout.automationDetailMaxWidth - 2 * inset : .infinity)
        .frame(maxWidth: .infinity, alignment: pad ? .leading : .center)
        .padding(.horizontal, inset)
        .padding(.bottom, SH.Space.m)
        .floatingBarFade()
    }

    /// The bar's main word, in 600.
    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.sh(.ui, weight: .semibold)) }
    }

    private func edit() {
        navigator.present(.automations(.edit(host: key.host, automation: key.automation)))
    }
}

/// One run of a triggered automation: an unread dot until its thread is opened, what fired it,
/// how it went, why it didn't start, and its pull request.
struct AutomationInboxRunRow: View, Equatable {
    let run: AutomationRunRow
    let open: (() -> Void)?

    static func == (a: Self, b: Self) -> Bool { a.run == b.run && (a.open == nil) == (b.open == nil) }

    var body: some View {
        HStack(spacing: SH.Space.s) {
            if let open {
                Button(action: open) { content }
                    .buttonStyle(.shRow(radius: SH.Radius.s))
                    .accessibilityHint("Opens its thread")
            } else {
                content
            }
            if let pr = run.pullRequestURL {
                Link("PR", destination: pr)
                    .buttonStyle(.settingsLink)
                    .shTouchTarget(height: SH.Height.touch)
                    .accessibilityLabel("Open pull request")
            }
        }
        .contextMenu {
            if let url = run.triggerURL { Link("Open on GitHub", destination: url) }
            if let pr = run.pullRequestURL { Link("Open Pull Request", destination: pr) }
        }
    }

    private var content: some View {
        let sh = Color.sh
        let state = AgentState(run.tone)
        return HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
            SHStatusDot(.running)
                .opacity(run.unread ? 1 : 0)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(run.trigger ?? "Run now")
                    .font(.sh(.ui, weight: run.unread ? .semibold : .regular))
                    .foregroundStyle(sh.textPrimary)
                    .lineLimit(2)
                HStack(spacing: SH.Space.s) {
                    Text(run.word).foregroundStyle(state.textColor)
                    Text([run.started, run.duration].compactMap { $0 }.joined(separator: " · "))
                        .font(.sh(.mono)).foregroundStyle(sh.textTertiary)
                }
                .font(.sh(.caption))
                .lineLimit(1)
                if let failure = run.failure {
                    Text(failure).font(.sh(.caption)).foregroundStyle(sh.failed).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: SH.Space.s)
            if open != nil {
                SettingsChevron()
            }
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([run.unread ? "Unread" : nil, run.trigger ?? "Run now", run.word, run.started, run.duration, run.failure]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

extension View {
    func deliveryReview(_ review: Binding<AutomationDeliveryReview?>, key: AutomationKey, store: AutomationsStore) -> some View {
        alert(item: review) { decision in
            Alert(title: Text(decision.title), message: Text(decision.message),
                  primaryButton: .destructive(Text("Start again")) {
                      if decision.key == key { store.confirmDelivery(decision) }
                  }, secondaryButton: .cancel())
        }
        .onChange(of: key) { review.wrappedValue = nil }
    }
}

/// An event waiting in a triggered automation's inbox.
struct AutomationPendingRowView: View, Equatable {
    let event: AutomationPendingRow
    let enabled: Bool
    let run: () -> Void
    let dismiss: () -> Void

    static func == (a: Self, b: Self) -> Bool { a.event == b.event && a.enabled == b.enabled }

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.s) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                if let url = event.url {
                    Link(destination: url) {
                        Text(event.summary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.sh(.ui)).foregroundStyle(sh.textPrimary).lineLimit(2)
                        .accessibilityHint("Opens it on GitHub")
                } else {
                    Text(event.summary).font(.sh(.ui)).foregroundStyle(sh.textPrimary).lineLimit(2)
                }
                Text(event.when).font(.sh(.mono)).foregroundStyle(sh.textTertiary)
            }
            HStack(spacing: SH.Space.m) {
                // Secondary: the footer's Run now stays the screen's one primary action.
                Button("Run now", systemImage: "play.fill", action: run)
                    .buttonStyle(.shTouchPill)
                    .accessibilityLabel("Run now: \(event.summary)")
                Button("Dismiss", action: dismiss)
                    .buttonStyle(.shTouchPill)
                    .accessibilityLabel("Dismiss: \(event.summary)")
            }
            .disabled(!enabled)
            .shTouchTarget(height: SH.Height.touch)
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
