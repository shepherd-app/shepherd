import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar

/// Where a page's header starts: clear of the window controls, with the sidebar button while the
/// sidebar is not docked (as the thread toolbar).
struct PageHeaderChrome {
    var leadingInset: CGFloat = 0
    var showSidebar: (() -> Void)?
}

/// What the Automations page's controls do. The page holds no state of its own: the filter and
/// the selection come back in its model.
struct AutomationsPageActions {
    var setFilter: (String) -> Void
    var select: (AutomationKey) -> Void
    var setEnabled: (AutomationKey, Bool) -> Void
    var run: (AutomationKey) -> Void
    var stop: (AutomationKey) -> Void
    var openThread: (FleetRef) -> Void
    var delete: (AutomationKey) -> Void
    var edit: (AutomationKey) -> Void
    var create: () -> Void
    var pause: (AutomationKey) -> Void = { _ in }
    var resume: (AutomationKey) -> Void = { _ in }
    var runEvent: (AutomationKey, String) -> Void = { _, _ in }
    var dismissEvent: (AutomationKey, String) -> Void = { _, _ in }
    /// Pause all triggers on a host (This Mac's `PageHost.localID`), or resume them.
    var setAllPaused: (UUID, Bool) -> Void = { _, _ in }
    var openURL: (URL) -> Void = { _ in }
    /// A Goal loop's page (its cycle, journal and runs), and its Pick sheet.
    var openLoop: (AutomationKey) -> Void = { _ in }
    var pick: (AutomationKey) -> Void = { _ in }
    var harnessSettings: (AutomationKey, AgentEngine) -> Void = { _, _ in }
}

/// The Loops page (LoopsList): the header with Pause all triggers, the filter and New loop, every
/// host's loops (Goals over Runs), and the selected one beside it: a Goal loop's card, or a Run
/// loop's detail with its trigger's state, what waits, its prompt, facts, runs (each opening its
/// thread), and Run now, Pause or Resume (Stop for a manual one's live run) with Edit.
struct AutomationsPage: View {
    let model: AutomationsPageModel
    let actions: AutomationsPageActions
    var chrome = PageHeaderChrome()

    var body: some View {
        VStack(spacing: 0) {
            SHDesignsBar("Loops", leadingInset: chrome.leadingInset, sidebar: chrome.showSidebar,
                         sidebarShortcut: KeybindingsStore.shared.display(.toggleSidebar)) {
                SHDesignsFilterField("Filter loops", text: Binding(get: { model.filter }, set: actions.setFilter))
                SHToolbarCapsule {
                    pause
                    Button("New loop", systemImage: "plus", action: actions.create)
                        .buttonStyle(.shBar)
                }
            }
            HStack(alignment: .top, spacing: AppLayout.automationPageGap) {
                LoopsTable(model: model, actions: actions)
                if let card = model.loopCard {
                    LoopListCard(card: card, actions: actions)
                        .equatable()
                        .frame(width: SHAutomationDetailMetrics.width)
                } else if let detail = model.detail {
                    AutomationDetailPane(detail: detail, actions: actions)
                        .equatable()
                        .frame(width: SHAutomationDetailMetrics.width)
                }
            }
            .padding(.leading, SHDesignsHomeMetrics.inset)
            .padding(.trailing, SH.Space.xl)
            .padding(.top, SH.Space.l)
            .padding(.bottom, SH.Space.xl)
            .frame(maxHeight: .infinity)
        }
        // The boards' window padding: the page sits inside the 8pt the sidebar's card leaves.
        .padding([.top, .trailing, .bottom], AppLayout.toolbarTop)
        .background(Color.sh.bgWindow)
    }

    /// Pause all triggers: one button on this Mac's while it is the only host with triggers (lit while paused), a menu with a toggle
    /// per host once others have their own (a checked host is paused). Nothing while no host has a trigger to pause.
    @ViewBuilder private var pause: some View {
        if !model.hostPauses.isEmpty {
            Menu {
                Section("Pause all triggers on") {
                    if model.hasTriggers || model.allPaused {
                        Toggle(PageHost.localName, isOn: Binding(get: { model.allPaused },
                                                                 set: { actions.setAllPaused(PageHost.localID, $0) }))
                    }
                    ForEach(model.hostPauses) { host in
                        Toggle(host.name, isOn: Binding(get: { host.paused }, set: { actions.setAllPaused(host.id, $0) }))
                    }
                }
            } label: {
                HStack(spacing: SH.Space.s) {
                    Text(model.pauseMenuTitle)
                    Image(systemName: "chevron.down").font(.shSans(SHAutomationDetailMetrics.chevron, .semibold)).foregroundStyle(Color.sh.textTertiary)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.shBar)
            .fixedSize()
            .accessibilityLabel("Pause all triggers")
            .accessibilityValue(model.pauseMenuTitle)
            .help("Stops every schedule and GitHub trigger on a host from starting runs. Run now still works.")
            SHBarDivider()
        } else if model.hasTriggers || model.allPaused {
            Button { actions.setAllPaused(PageHost.localID, !model.allPaused) } label: {
                Label("Pause all triggers", systemImage: "pause")
            }
            .buttonStyle(.shBar)
            .background(model.allPaused ? Color.sh.bgSelected : Color.clear, in: Capsule())
            .accessibilityValue(model.allPaused ? "on" : "off")
            .accessibilityAddTraits(.isToggle)
            .help("Stops every schedule and GitHub trigger on this Mac from starting runs. Run now still works.")
            SHBarDivider()
        }
    }
}

/// Why a loop's trigger stopped, with Resume where that fixes it.
private struct TriggerBanner: View {
    let banner: AutomationsPageBanner
    let key: AutomationKey
    let canEdit: Bool
    let actions: AutomationsPageActions

    var body: some View {
        SHBanner(banner.state, title: banner.title, message: banner.message) {
            if banner.canResume {
                Button("Resume") { actions.resume(key) }
                    .buttonStyle(.sh(.secondary, size: .s))
                    .disabled(!canEdit)
            } else if banner.resumesAll {
                Button("Resume all") { actions.setAllPaused(key.host, false) }
                    .buttonStyle(.sh(.secondary, size: .s))
                    .disabled(!canEdit)
            }
        }
    }
}

/// The selected automation beside the table, as a card (NavAutomations' `.dcard`): its name and
/// what it starts, its prompt, its facts, its recent runs, and Run now (Stop while a run is
/// live) with Pause or Resume and Edit. The card hugs its content and scrolls past the page's height.
struct AutomationDetailPane: View, Equatable {
    let detail: AutomationsPageDetail
    let actions: AutomationsPageActions

    nonisolated static func == (a: AutomationDetailPane, b: AutomationDetailPane) -> Bool { a.detail == b.detail }

    var body: some View {
        let M = SHAutomationDetailMetrics.self
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 0) {
                content
                footer
            }
            VStack(alignment: .leading, spacing: 0) {
                ScrollView { content }
                footer
            }
        }
        .padding(.bottom, M.cardBottom)
        .frame(maxWidth: .infinity, alignment: .top)
        .shCard(radius: M.radius, lift: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var content: some View {
        let M = SHAutomationDetailMetrics.self
        return VStack(alignment: .leading, spacing: 0) {
            header
            if let banner = detail.banner {
                TriggerBanner(banner: banner, key: detail.key, canEdit: detail.canEdit, actions: actions)
                    .padding(.horizontal, M.side)
                    .padding(.top, M.labelTop)
            }
            if !detail.pending.isEmpty {
                VStack(alignment: .leading, spacing: SH.Space.m) {
                    label("Waiting · \(detail.pending.count)")
                    Text("Each waits for a free run. Run now starts it past the limits.")
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, M.side)
                    ForEach(detail.pending) { event in
                        let key = detail.key
                        SHAutomationPendingEvent(event.title, waited: event.waited, enabled: detail.canRun,
                                                 run: { actions.runEvent(key, event.id) },
                                                 dismiss: { actions.dismissEvent(key, event.id) })
                            .padding(.horizontal, M.side)
                    }
                }
            }
            // A triggered automation is an inbox: its runs lead, its definition follows.
            if detail.triggered { runs }
            label("Prompt")
            Text(detail.prompt)
                .font(.sh(.ui, weight: .regular))
                .lineSpacing(M.promptLineSpacing)
                .foregroundStyle(Color.sh.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, M.promptVertical)
                .padding(.horizontal, M.promptHorizontal)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: M.promptRadius))
                .padding(.horizontal, M.side)
            VStack(alignment: .leading, spacing: M.factGap) {
                ForEach(detail.facts) { fact in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(fact.label)
                            .font(.sh(.ui, weight: .regular))
                            .foregroundStyle(Color.sh.textSecondary)
                            .frame(width: M.factLabel, alignment: .leading)
                        Text(fact.value)
                            .font(fact.mono ? .shMono(SHTextStyle.ui.size) : .sh(.ui, weight: .regular))
                            .foregroundStyle(Color.sh.textPrimary)
                            .lineLimit(3)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, M.labelTop)
            .padding(.horizontal, M.side)
            if !detail.triggered { runs }
        }
    }

    private func label(_ title: String) -> some View {
        let M = SHAutomationDetailMetrics.self
        return Text(title)
            .font(.sh(.caption))
            .foregroundStyle(Color.sh.textTertiary)
            .padding(.top, M.labelTop)
            .padding(.bottom, M.labelBottom)
            .padding(.horizontal, M.side)
            .accessibilityAddTraits(.isHeader)
    }

    private var header: some View {
        let M = SHAutomationDetailMetrics.self
        return VStack(alignment: .leading, spacing: SH.Space.xxs) {
            Text(detail.name)
                .font(.shSans(M.titleSize, .semibold))
                .foregroundStyle(Color.sh.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(detail.startupIssue.map { "Can't start: \($0.message)" } ?? detail.summary)
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(detail.startupIssue == nil ? Color.sh.textSecondary : AgentState.failed.textColor)
                .fixedSize(horizontal: false, vertical: true)
            if let thread = detail.uncertainRun?.agent {
                action("Open original thread", nil, main: true) { actions.openThread(thread) }
            }
            if let engine = detail.startupIssue?.settingsEngine, detail.canEdit {
                action("\(HarnessModelPicker.name(of: engine)) settings", nil, main: false) {
                    actions.harnessSettings(detail.key, engine)
                }
            }
        }
        .padding(.top, M.headerTop)
        .padding(.bottom, M.headerBottom)
        .padding(.horizontal, M.side)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var runs: some View {
        VStack(alignment: .leading, spacing: 0) {
            label(detail.triggered ? "Runs" : "Recent runs")
            if let note = detail.runsNote {
                Text(note).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .padding(.horizontal, SHAutomationDetailMetrics.side)
            } else if detail.triggered {
                VStack(spacing: 0) {
                    ForEach(detail.runs) { run in
                        SHAutomationInboxRun(run.trigger ?? "Run now", started: run.started, word: run.word, state: run.state,
                                             duration: run.duration, unread: run.unread, failure: run.failure,
                                             open: run.thread.map { thread in { actions.openThread(thread) } },
                                             openPullRequest: run.pullRequest.map { url in { actions.openURL(url) } })
                    }
                }
                .padding(.horizontal, SH.Space.m)
            } else {
                VStack(spacing: 0) {
                    ForEach(detail.runs) { run in
                        VStack(alignment: .leading, spacing: SH.Space.xxs) {
                            SHAutomationRunLine(started: run.started, word: run.word, state: run.state, duration: run.duration,
                                                open: run.thread.map { thread in { actions.openThread(thread) } })
                            if let reason = run.failure {
                                Text(reason).font(.sh(.caption)).foregroundStyle(AgentState.failed.textColor)
                                    .padding(.horizontal, SHAutomationDetailMetrics.side)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Run now, Pause and Edit as the board's plain words: the main one in `textPrimary`, the rest quiet.
    private var footer: some View {
        let M = SHAutomationDetailMetrics.self
        let key = detail.key
        return HStack(spacing: M.actionGap) {
            if detail.live && !detail.triggered {
                action("Stop", "stop.fill", main: true) { actions.stop(key) }
                    .disabled(!detail.canStop)
            } else if let original = detail.uncertainRun {
                SHDeliveryRetryButton("Run now…") { actions.run(key) }
                    .id(original.id)
                    .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                    .disabled(!detail.canRun)
            } else {
                action("Run now", "play.fill", main: true) { actions.run(key) }
                    .disabled(!detail.canRun)
            }
            if detail.triggered {
                // A paused trigger's banner holds Resume.
                if let paused = detail.paused, !(paused && detail.banner?.canResume == true) {
                    action(paused ? "Resume" : "Pause", nil, main: false) { paused ? actions.resume(key) : actions.pause(key) }
                        .disabled(!detail.canEdit)
                }
            }
            action(detail.triggered ? detail.startupIssue?.editTitle ?? "Edit" : "Edit", nil, main: false) { actions.edit(key) }
                .disabled(!detail.canEdit)
            if let reason = detail.readOnlyReason {
                Text(reason)
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textTertiary)
                    .lineLimit(2)
            }
        }
        .padding(.top, M.actionTop)
        .padding(.bottom, M.actionBottom)
        .padding(.horizontal, M.side)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func action(_ title: String, _ symbol: String?, main: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: SH.Space.s) {
                if let symbol { Image(systemName: symbol).font(.shSans(SHAutomationDetailMetrics.actionGlyph - SH.Space.xxs)).accessibilityHidden(true) }
                Text(title)
            }
        }
        .buttonStyle(.shLink(color: main ? Color.sh.textPrimary : Color.sh.textSecondary,
                             font: .sh(.ui, weight: main ? .medium : .regular)))
    }
}

// MARK: Loops

/// The Loops list's measures (LoopsList).
enum LoopsListMetrics {
    /// Switch, Loop, Goal, Now, Trigger, Last.
    static let columns: [SHTableColumns.Column] = [.fixed(SHAutomationTableMetrics.switchColumn), .flex(1.1), .flex(1.2),
                                                   .fixed(nowColumn), .flex(1.3), .flex(1.4)]
    static let nowColumn: CGFloat = 72
    static let sectionTop: CGFloat = SH.Space.l
}

/// The Loops list (LoopsList): the day's digest, then Goals and
/// Runs under one head (Loop · Goal · Now · Trigger · Last).
struct LoopsTable: View {
    let model: AutomationsPageModel
    let actions: AutomationsPageActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let digest = model.digest {
                LoopDigestStrip(subtitle: digest.subtitle, items: digest.items)
                    .padding(.horizontal, SHAutomationTableMetrics.rowInset)
                Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
                    .padding(.horizontal, SHAutomationTableMetrics.rowInset)
                    .padding(.bottom, SH.Space.s)
            }
            SHAutomationHead(["", "Loop", "Goal", "Now", "Trigger", "Last"], columns: LoopsListMetrics.columns)
            if let empty = model.emptyText {
                Text(empty)
                    .shText(.caption)
                    .foregroundStyle(Color.sh.textTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: AppLayout.automationEmptyMaxWidth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        section("Goals", model.goalRows)
                        section("Runs", model.runRows)
                    }
                }
                .scrollIndicators(.automatic)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private func section(_ title: String, _ rows: [AutomationsPageRow]) -> some View {
        if !rows.isEmpty {
            HStack(spacing: SH.Space.s) {
                Text(title)
                Text("\(rows.count)")
            }
            .font(.sh(.caption))
            .foregroundStyle(Color.sh.textTertiary)
            .padding(.horizontal, SHAutomationTableMetrics.rowInset)
            .padding(.top, LoopsListMetrics.sectionTop)
            .padding(.bottom, SH.Space.s)
            .accessibilityAddTraits(.isHeader)
            ForEach(rows) { row in
                LoopTableRowView(row: row, actions: actions)
                    .equatable()
            }
        }
    }
}

/// One loop in the list: its switch and name, its goal, the metric now, what starts it, and the
/// last thing that happened. A click selects it; a Goal loop's menu opens its page.
struct LoopTableRowView: View, Equatable {
    let row: AutomationsPageRow
    let actions: AutomationsPageActions

    nonisolated static func == (a: LoopTableRowView, b: LoopTableRowView) -> Bool { a.row == b.row }

    var body: some View {
        let _ = SHRenderProbe.tick("loops.row")
        let sh = Color.sh
        let M = SHAutomationTableMetrics.self
        let key = row.key
        let loop = row.loop
        ZStack {
            Button { actions.select(key) } label: { Color.clear.contentShape(Rectangle()) }
                .buttonStyle(.shRow(selected: row.selected, radius: M.rowRadius))
                .simultaneousGesture(TapGesture(count: 2).onEnded { if loop?.isGoal == true { actions.openLoop(key) } })
                .accessibilityLabel([row.name, row.enabled ? "on" : "off", row.unread > 0 ? "\(row.unread) unread" : nil, row.note,
                                     loop.map { "runs on \($0.runsOn)" }, loop?.goal, loop?.now.map { "now \($0) \(loop?.nowUnit ?? "")" },
                                     loop?.trigger, loop?.last ?? row.lastRun?.text].compactMap { $0 }.joined(separator: ", "))
                .help(row.note.map { [$0, loop?.runsOn].compactMap { $0 }.joined(separator: "\n") } ?? "")
                .accessibilityAddTraits(row.selected ? .isSelected : [])
            SHTableColumns(LoopsListMetrics.columns, spacing: M.columnGap) {
                Color.clear.frame(height: 1)
                // Under the name: what is wrong or waiting with its trigger ("Paused · gh isn't signed in"), as the
                // Automations table's note did; otherwise where it runs, as its Host column did (a Fleet runs as one
                // unit). One line keeps the row 44pt; the tooltip and VoiceOver give both.
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    HStack(spacing: SH.Space.s) {
                        Text(row.name)
                            .font(.sh(.ui, weight: .medium))
                            .foregroundStyle(row.enabled ? sh.textPrimary : sh.textTertiary)
                            .lineLimit(1)
                        if row.unread > 0 { SHCountBadge(row.unread) }
                    }
                    if let note = row.note {
                        Text(note)
                            .font(.sh(.caption))
                            .foregroundStyle(row.noteState?.textColor ?? sh.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if let runsOn = loop?.runsOn, !runsOn.isEmpty {
                        Text(runsOn)
                            .font(.sh(.caption))
                            .foregroundStyle(sh.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                cell(loop?.goal ?? "", color: row.enabled ? sh.textSecondary : sh.textTertiary)
                Group {
                    if let now = loop?.now {
                        (Text(now).foregroundStyle(sh.textPrimary)
                            + Text(LoopWords.unitSuffix(loop?.nowUnit ?? "")).foregroundStyle(sh.textTertiary))
                            .font(.sh(.ui, weight: .regular))
                            .lineLimit(1)
                    } else {
                        Color.clear.frame(height: 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: M.triggerGap) {
                    Image(systemName: loop?.triggerGlyph ?? row.triggerGlyph)
                        .font(.shSans(M.triggerGlyph))
                        .frame(width: M.triggerGlyph)
                        .accessibilityHidden(true)
                    Text(loop?.trigger ?? row.trigger).font(.sh(.ui, weight: .regular)).lineLimit(1)
                }
                .foregroundStyle(row.enabled ? sh.textSecondary : sh.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    // An off loop's switch and muted row say it's off; Last still says how it last went, and
                    // what waits on you keeps its color.
                    if let last = loop?.last {
                        let tone = loop?.lastTone ?? .normal
                        cell(last, color: last.isEmpty || (!row.enabled && tone != .attention) ? sh.textTertiary : color(tone))
                    } else if let outcome = row.lastRun {
                        SHRunOutcomeLabel(outcome)
                    } else {
                        Color.clear.frame(height: 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .allowsHitTesting(false)
            .padding(.horizontal, M.rowInset)
            // The switch sits above the row's button so a flip never selects it.
            SHTableColumns(LoopsListMetrics.columns, spacing: M.columnGap) {
                SHAutomationSwitch(row.name, isOn: row.enabled, toggle: row.canToggle ? { actions.setEnabled(key, $0) } : nil)
                    .environment(\.shControlScale, .tweak)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, M.rowInset)
        }
        .frame(minHeight: M.rowHeight)
        .contextMenu {
            if loop?.isGoal == true {
                Button("Open Loop") { actions.openLoop(key) }
                Divider()
            } else if let run = row.run {
                Button("Open Run") { actions.openThread(run) }
                Divider()
            }
            if row.live {
                Button("Stop") { actions.stop(key) }.disabled(!row.canStop)
            } else if row.reviewDelivery {
                Button("Review delivery") { actions.select(key) }
            } else {
                Button("Run Now") { actions.run(key) }.disabled(!row.canRun)
            }
            Button("Edit…") { actions.edit(key) }.disabled(!row.canEdit)
            Divider()
            Button("Delete Loop", role: .destructive) { actions.delete(key) }.disabled(!row.canEdit)
            if !row.canEdit, let reason = row.disabledReason { Text(reason) }
        }
    }

    private func cell(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(_ tone: LoopTone) -> Color {
        switch tone {
        case .quiet: Color.sh.textTertiary
        case .normal: Color.sh.textSecondary
        case .attention: Color.sh.lanternText
        case .failed: Color.sh.failed
        }
    }
}

/// The selected Goal loop beside the list (LoopsList's card): its name and kind, its metric and
/// chart, its newest cycle's steps, its last lesson, and Pick an option (while a pick waits),
/// Run now and Pause. Its name opens the loop's page.
struct LoopListCard: View, Equatable {
    let card: LoopCardModel
    let actions: AutomationsPageActions

    nonisolated static func == (a: LoopListCard, b: LoopListCard) -> Bool { a.card == b.card }

    var body: some View {
        let M = SHAutomationDetailMetrics.self
        let key = card.key
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Button { actions.openLoop(key) } label: {
                            Text(card.name).font(.shSans(SHLoopMetrics.titleSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                        }
                        .buttonStyle(.plain)
                        .help("Open the loop's cycle and journal")
                        .accessibilityAddTraits(.isHeader)
                        Text(card.summary).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                    }
                    .padding(.top, M.headerTop)
                    if let problem = card.problem {
                        SHBanner(.failed, title: "Part of this loop can't be read", message: problem) { EmptyView() }
                            .padding(.top, M.labelTop)
                    }
                    // Why its trigger stopped and what waits, as the Automations detail showed them.
                    if let banner = card.banner {
                        TriggerBanner(banner: banner, key: key, canEdit: card.canEdit, actions: actions)
                            .padding(.top, M.labelTop)
                    }
                    if !card.pending.isEmpty {
                        VStack(alignment: .leading, spacing: SH.Space.m) {
                            Text("Waiting · \(card.pending.count)").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(card.pending) { event in
                                SHAutomationPendingEvent(event.title, waited: event.waited, enabled: card.canRun,
                                                         run: { actions.runEvent(key, event.id) },
                                                         dismiss: { actions.dismissEvent(key, event.id) })
                            }
                        }
                        .padding(.top, M.labelTop)
                    }
                    if card.target != nil { metric }
                    if let title = card.cycleTitle {
                        Text(title)
                            .font(.sh(.ui, weight: .regular))
                            .foregroundStyle(Color.sh.textTertiary)
                            .padding(.top, SH.Space.xl)
                            .padding(.bottom, SH.Space.m)
                        VStack(alignment: .leading, spacing: SH.Space.m) {
                            ForEach(card.steps) { step in
                                HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                                    Text(step.title).foregroundStyle(Color.sh.textSecondary).frame(width: M.factLabel + SH.Space.xxl, alignment: .leading)
                                    Text(step.word)
                                        .foregroundStyle(step.attention ? Color.sh.lanternText : step.later ? Color.sh.textTertiary : Color.sh.textPrimary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let took = step.took { Text(took).foregroundStyle(Color.sh.textTertiary) }
                                }
                                .font(.sh(.ui, weight: .regular))
                                .accessibilityElement(children: .combine)
                            }
                        }
                    } else {
                        Text("No cycles yet. Run now starts one.")
                            .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                            .padding(.top, SH.Space.xl)
                    }
                    if let lesson = card.lesson {
                        Text("Last lesson").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .padding(.top, SH.Space.xl).padding(.bottom, SH.Space.s)
                        Text(lesson)
                            .font(.sh(.ui, weight: .regular))
                            .foregroundStyle(Color.sh.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, M.promptVertical)
                            .padding(.horizontal, M.promptHorizontal)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: M.promptRadius))
                    }
                }
                .padding(.horizontal, M.side)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .padding(.bottom, M.cardBottom)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .top)
        .shCard(radius: M.radius, lift: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var metric: some View {
        VStack(alignment: .leading, spacing: SH.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                Text(card.value ?? "—").font(.shSans(SHLoopMetrics.valueSize, .semibold)).foregroundStyle(Color.sh.textPrimary)
                if let unit = card.unit, card.value != nil {
                    Text(unit).font(.shSans(SHLoopMetrics.valueUnitSize)).foregroundStyle(Color.sh.textSecondary)
                }
                Spacer(minLength: SH.Space.m)
                if let target = card.target { Text(target).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary) }
            }
            if !card.points.isEmpty {
                LoopMetricChart(points: card.points, target: card.targetValue,
                                targetLabel: card.targetValue.map { LoopWords.number($0) }, marks: card.marks)
                    .equatable()
                    .frame(height: SHLoopMetrics.sparklineHeight)
            }
        }
        .padding(.top, SH.Space.xl)
    }

    private var footer: some View {
        let M = SHAutomationDetailMetrics.self
        let key = card.key
        return HStack(spacing: M.actionGap) {
            if card.canPick {
                Button("Pick an option") { actions.pick(key) }
                    .buttonStyle(.shLink(color: Color.sh.textPrimary, font: .sh(.ui, weight: .medium)))
            }
            Button { actions.run(key) } label: {
                HStack(spacing: SH.Space.s) {
                    Image(systemName: "play.fill").font(.shSans(M.actionGlyph - SH.Space.xxs)).accessibilityHidden(true)
                    Text("Run now")
                }
            }
            .buttonStyle(.shLink(color: Color.sh.textPrimary, font: .sh(.ui, weight: card.canPick ? .regular : .medium)))
            .disabled(!card.canRun)
            .help("Starts a cycle now, outside its triggers")
            // A paused trigger's banner holds Resume.
            if let paused = card.paused, !(paused && card.banner?.canResume == true) {
                Button(paused ? "Resume" : "Pause") { paused ? actions.resume(key) : actions.pause(key) }
                    .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui, weight: .regular)))
                    .disabled(!card.canEdit)
            }
        }
        .padding(.top, M.actionTop)
        .padding(.bottom, M.actionBottom)
        .padding(.horizontal, M.side)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
