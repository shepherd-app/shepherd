import AppKit
import Foundation
import ShepherdCore
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions
@testable import ShepherdSidebar

/// Loops on the Mac (the LoopsList, LoopCycle, LoopPick,
/// LoopJournal and LoopEditor boards), drawn from a host's real loop files: the fixture writes
/// cycles, readings and a journal through the host's `LoopStore`, and the view model reads them
/// over `loops.v1` as the app does.
extension PreviewTests {
    /// The main column in the boards' 1440×900 window: right of the sidebar card and its 8pt inset.
    private static let loopPageSize = CGSize(width: 1440 - AppLayout.sidebarDefaultWidth - SHSidebarMetrics.panelInset, height: 900)

    struct LoopFixture {
        let workspace: PreviewWorkspace
        let latency: Automation
        /// Every automation as the page shows it: on (the fixture saves them off, so nothing fires while it renders).
        let shown: ShepherdState

        var key: AutomationKey { AutomationKey(host: PageHost.localID, automation: latency.id) }
    }

    private static let weekdays = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0"))
    private static let weekly = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0"))
    private static let daily8 = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0"))

    /// Checkout latency waits on cycle 7's pick with three options; Security merged a PR, CI health
    /// met its goal and Bug backlog is building; three Run loops beside them, one off.
    func loopFixture() async throws -> LoopFixture {
        _ = NSApplication.shared
        let workspace = try PreviewWorkspace()
        let space = Space(name: "storefront", path: workspace.dir.path)
        let latency = Automation(name: "Checkout latency",
                                 prompt: "Work in services/checkout and web/checkout. Measure before and after with the bench script. Prefer small, reversible changes; show before and after timings in the PR.",
                                 cwd: space.path, enabled: false, trigger: Self.weekdays,
                                 loop: LoopSpec(goal: "p95 checkout latency under 300 ms",
                                                metric: LoopMetricSpec(source: .command("scripts/bench-checkout.sh --p95"), unit: "ms", target: 300),
                                                placement: .auto))
        let security = Automation(name: "Security", prompt: "Close high and critical alerts.", cwd: space.path, enabled: false, trigger: Self.weekly,
                                  loop: LoopTemplate.builtIns[0].loop)
        let ci = Automation(name: "CI health", prompt: "Keep main green.", cwd: space.path, enabled: false, trigger: Self.daily8,
                            loop: LoopSpec(goal: "Main green, flakes under 2%",
                                           metric: LoopMetricSpec(source: .ci(workflow: "ci.yml", measure: .passRate, runs: 20), unit: "%",
                                                                  better: .higher, target: 95)))
        let bugs = Automation(name: "Bug backlog", prompt: "Work the backlog down.", cwd: space.path, enabled: false, trigger: Self.daily8,
                              loop: LoopSpec(goal: "Under 20 open bugs",
                                             metric: LoopMetricSpec(source: .githubCount(query: "is:issue is:open label:bug"), unit: "bugs", target: 20)))
        let nightly = Automation(name: "Nightly migrations dry run", prompt: "Dry-run the migrations.", cwd: space.path, enabled: false,
                                 trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=2;BYMINUTE=0")))
        let merge = Automation(name: "Merge PR #24 after CI", prompt: "Merge it once CI passes.", cwd: space.path, enabled: false)
        let stale = Automation(name: "Stale branch cleanup", prompt: "Delete merged branches.", cwd: space.path, enabled: false,
                               trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=FR;BYHOUR=17;BYMINUTE=0")))
        let automations = [latency, security, ci, bugs, nightly, merge, stale]
        try await workspace.seed(ShepherdState(spaces: [space], automations: automations))

        // The store is the server queue's; the app reads every loop once it is written.
        try workspace.server.queue.sync { try seedLoops(workspace.server.loopStore, latency: latency, security: security, ci: ci, bugs: bugs) }
        workspace.server.loopStore.flush()
        let vm = workspace.vm
        await vm.loadLoops()
        #expect(vm.loopRecords[AutomationKey(host: PageHost.localID, automation: latency.id)]?.latest?.phase == .picking,
                "the host's cycle reached the view model over loops.v1")
        var shown = workspace.server.state
        for index in shown.automations.indices where shown.automations[index].id != stale.id { shown.automations[index].enabled = true }
        return LoopFixture(workspace: workspace, latency: latency, shown: shown)
    }

    private func seedLoops(_ store: LoopStore, latency: Automation, security: Automation, ci: Automation, bugs: Automation) throws {
        let now = Date().timeIntervalSince1970
        let day = 86_400.0
        let nine = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!.timeIntervalSince1970
        // Sixty days of readings, stepping down at each merged PR.
        for index in 0..<240 {
            let at = now - 60 * day + Double(index) * day / 4
            let base = at < now - 45 * day ? 492.0 : at < now - 20 * day ? 455.0 : at < now - 2 * day ? 433.0 : 412.0
            store.appendReading(latency.id, LoopReading(at: at, value: base + 5 * sin(Double(index) / 3) + 2 * sin(Double(index) * 1.7)))
        }
        store.appendReading(latency.id, LoopReading(at: now, value: 412))
        for (automation, values) in [(security, [3.0, 3, 2, 1]), (ci, [93.0, 95, 96, 97]), (bugs, [36.0, 36, 35, 34])] {
            for (index, value) in values.enumerated() {
                store.appendReading(automation.id, LoopReading(at: now - Double(values.count - index) * day, value: value))
            }
        }
        func step(_ step: LoopStep, _ start: Double, minutes: Double, state: LoopStepRecord.State = .done) -> LoopStepRecord {
            LoopStepRecord(step: step, agentID: AgentID(), state: state, startedAt: start, endedAt: state == .running ? nil : start + minutes * 60)
        }
        let merged = { (number: Int, title: String, cycle: Int, at: Double, before: Double, after: Double, lesson: String) in
            LoopCycle(number: cycle, trigger: "on schedule", startedAt: at, endedAt: at + day, phase: .done,
                      steps: [step(.suggest, at, minutes: 4), step(.solutions, at + 300, minutes: 9), step(.build, at + 3600, minutes: 40),
                              step(.reflect, at + day - 600, minutes: 6)],
                      options: [LoopOption(id: "c\(cycle)a", suggestionID: "c\(cycle)s", letter: "A", title: title)],
                      pick: LoopPick(optionID: "c\(cycle)a", at: at + 1800),
                      pullRequestURL: "https://github.com/acme/storefront/pull/\(number)", prState: .merged,
                      reflection: LoopReflection(outcome: .helped, lesson: lesson, before: before, after: after), tokens: 1_900_000)
        }
        try store.saveCycle(latency.id, merged(302, "Batch inventory checks", 3, now - 20 * day, 454, 433,
                                               "Batching inventory checks removed two round trips."))
        try store.saveCycle(latency.id, LoopCycle(number: 4, trigger: "on schedule", startedAt: now - 9 * day, endedAt: now - 9 * day + 300,
                                                  phase: .nothingToDo, steps: [step(.suggest, now - 9 * day, minutes: 5)]))
        try store.saveCycle(latency.id, LoopCycle(number: 5, trigger: "on schedule", startedAt: now - 6 * day, endedAt: now - 5 * day, phase: .done,
                                                  suggestions: [LoopSuggestion(id: "c5s", title: "Move pricing to the edge", state: .dismissed,
                                                                               dismissReason: "Too much infra for now.")],
                                                  options: [LoopOption(id: "c5a", suggestionID: "c5s", letter: "A", title: "Move pricing to the edge")],
                                                  pick: LoopPick(optionID: "c5a", at: now - 6 * day),
                                                  pullRequestURL: "https://github.com/acme/storefront/pull/307", prState: .closed))
        try store.saveCycle(latency.id, merged(311, "Precompute shipping zones", 6, now - 3 * day, 450, 412,
                                               "Per-region lookups dominate p95; caching them pays off."))
        let suggestions = [
            LoopSuggestion(id: "tax", title: "Cache tax rates per region",
                           evidence: ["trace checkout/tax 248 ms p95", "issue #288 \u{201C}Slow totals in EU\u{201D}"],
                           impact: "The tax service is called on every cart update; 61% of p95 time is spent waiting on it.", state: .solved),
            LoopSuggestion(id: "widget", title: "Defer the recommendations widget", evidence: ["Lighthouse run, 2 days ago"],
                           impact: "It renders before the total and blocks the first paint by about 70 ms on mobile."),
            LoopSuggestion(id: "address", title: "Drop the duplicate address validation", evidence: ["issue #301"],
                           impact: "The client and the server both validate; the client call adds a round trip.", state: .dismissed,
                           dismissReason: "Needed for Apple Pay"),
        ]
        let options = [
            LoopOption(id: "a", suggestionID: "tax", letter: "A", title: "Precompute at deploy",
                       summary: "Bake a region \u{2192} rate table into the build and refresh it nightly.",
                       pros: ["Fastest: no call at checkout"], cons: ["Stale for up to a day after a rate change", "Needs a nightly job"],
                       scope: "5 files, about 220 lines", risk: "Medium: stale rates", expect: "\u{2212}90 to \u{2212}110 ms"),
            LoopOption(id: "b", suggestionID: "tax", letter: "B", title: "In-memory cache, 10-minute TTL",
                       summary: "Cache each region\u{2019}s rates in the checkout service; a miss calls the tax service as today.",
                       pros: ["Small change, easy to revert", "Rates are at most 10 minutes old"], cons: ["Cold pods still pay the first call"],
                       scope: "3 files, about 120 lines", risk: "Low", expect: "\u{2212}70 to \u{2212}90 ms", recommended: true),
            LoopOption(id: "c", suggestionID: "tax", letter: "C", title: "Show the total while tax loads",
                       summary: "Render the order total right away with an estimate and fill in tax when it arrives.",
                       pros: ["Feels instant on every device"], cons: ["p95 itself barely moves", "A visible change: needs design review"],
                       scope: "4 files, UI and copy", risk: "Low", expect: "Perceived only", designRef: UUID().uuidString),
        ]
        try store.saveCycle(latency.id, LoopCycle(number: 7, revision: 5, trigger: "on schedule", startedAt: nine, phase: .picking,
                                                  steps: [step(.suggest, nine, minutes: 4), step(.solutions, nine + 240, minutes: 11)],
                                                  suggestions: suggestions, options: options, tokens: 1_300_000))
        try store.saveCycle(security.id, merged(311, "Bump the image library", 2, now - day - 3 * 3600, 3, 1, "Most alerts were one transitive dependency."))
        try store.saveCycle(ci.id, LoopCycle(number: 5, startedAt: now - 2 * day, endedAt: now - 2 * day + 600, phase: .done,
                                             reflection: LoopReflection(outcome: .helped, lesson: "Retrying the network suite hid the flake; pin the mock server.", goalMet: true)))
        try store.saveCycle(bugs.id, LoopCycle(number: 4, startedAt: now - 3600, phase: .building,
                                               steps: [step(.suggest, now - 3600, minutes: 6), step(.solutions, now - 3000, minutes: 8),
                                                       step(.build, now - 840, minutes: 0, state: .running)]))
        let journal: [LoopJournalEntry] = [
            LoopJournalEntry(at: now - 30 * day, kind: .note, text: "Don't touch the payment SDK until the Q1 upgrade.", pinned: true),
            LoopJournalEntry(at: now - 19 * day, kind: .lesson, cycle: 3, text: "Batching inventory checks removed two round trips.", detail: "helped, \u{2212}21 ms"),
            LoopJournalEntry(at: now - 5 * day, kind: .lesson, cycle: 5, text: "Infra moves (edge, new services) are out of scope for this loop.", detail: "rejected"),
            LoopJournalEntry(at: now - 3 * day - 3600, kind: .dismissal, text: "You dismissed \u{201C}Drop the duplicate address validation\u{201D}", detail: "\u{201C}Needed for Apple Pay\u{201D}"),
            LoopJournalEntry(at: now - 2 * day, kind: .prMerged, text: "PR #311 merged by you", detail: "Precompute shipping zones · 3 files"),
            LoopJournalEntry(at: now - day, kind: .lesson, cycle: 6,
                             text: "Per-region lookups dominate p95; caching them pays off. Next: look at what remains on the tax path.",
                             detail: "helped, \u{2212}38 ms"),
            LoopJournalEntry(at: nine, kind: .cycleStarted, cycle: 7, text: "Cycle 7 started on schedule", detail: "Reading: 412 ms"),
            LoopJournalEntry(at: nine + 240, kind: .suggestion, cycle: 7, text: "3 suggestions",
                             detail: "Suggest thread · read the metric, 4 traces and issues #288 and #301"),
            LoopJournalEntry(at: nine + 900, kind: .suggestion, cycle: 7, text: "3 options ready for \u{201C}Cache tax rates\u{201D}",
                             detail: "Solutions thread · 11m · recommends B"),
        ]
        for entry in journal { store.append(latency.id, entry) }
        let today = LoopStore.day(Date(), calendar: .current)
        store.saveDigest(LoopDigest(day: today, builtAt: now, items: [
            LoopDigest.Item(automationID: latency.id, name: "Checkout latency", metric: 412, change: -6, unit: "ms", cycles: 1, picksWaiting: 1),
            LoopDigest.Item(automationID: security.id, name: "Security", metric: 1, change: -2, unit: "alert", prsMerged: 1),
            LoopDigest.Item(automationID: ci.id, name: "CI health", metric: 97, unit: "%", goalState: .met),
            LoopDigest.Item(automationID: bugs.id, name: "Bug backlog", metric: 34, change: -2, unit: "open", cycles: 1),
        ]))
    }

    /// `offRun`: the off Stale branch cleanup's last run, when it has one.
    /// `problems`: loops whose triggers aren't watching, by name.
    private func loopsPage(_ fixture: LoopFixture, offRun: AutomationRun? = nil,
                           problems: [String: AutomationTriggerStatus] = [:]) -> AutomationsPageModel {
        let vm = fixture.workspace.vm
        let local = AutomationHost(id: PageHost.localID, name: PageHost.localName, connected: true, manageable: true, state: fixture.shown,
                                   triggers: true)
        let now = Date().timeIntervalSince1970
        func key(_ name: String) -> AutomationKey {
            AutomationKey(host: PageHost.localID, automation: fixture.shown.automations.first { $0.name == name }!.id)
        }
        // How the Run loops' last runs went, and each loop's trigger watching.
        let runs = [key("Nightly migrations dry run"): [AutomationRun(startedAt: now - 6 * 3600, settledAt: now - 6 * 3600 + 300, result: .finished)],
                    key("Merge PR #24 after CI"): [AutomationRun(startedAt: now - 5 * 3600, settledAt: now - 5 * 3600 + 60, result: .finished)],
                    key("Stale branch cleanup"): offRun.map { [$0] } ?? []]
        let triggers = Dictionary(uniqueKeysWithValues: fixture.shown.automations.map {
            (key($0.name), problems[$0.name] ?? AutomationTriggerStatus(state: .active))
        })
        return AutomationsPageModel.make(hosts: [local], runs: runs, selection: fixture.key, filter: "", triggers: triggers,
                                         loops: vm.loopsPageInput)
    }

    private func loopPage(_ fixture: LoopFixture) throws -> LoopPageModel {
        let automation = try #require(fixture.shown.automations.first { $0.id == fixture.latency.id })
        return try #require(LoopPageModel.make(key: fixture.key, automation: automation, record: fixture.workspace.vm.loopRecords[fixture.key],
                                               runCount: 14, canEdit: true, canRun: true, paused: false, hostName: nil))
    }

    @Test func loopsList() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let model = loopsPage(fixture)
        #expect(model.goalRows.map(\.name) == ["Checkout latency", "Security", "CI health", "Bug backlog"])
        #expect(model.loopCard?.canPick == true)
        try await Preview.render("loops-list", size: Self.loopPageSize) {
            AutomationsPage(model: model, actions: Self.noAutomationActions)
        }
    }

    /// An off loop whose last run ended asking you: its switch and muted row say off, Last still says it asked.
    @Test func loopsListOffLoopKeepsItsLastRun() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let now = Date().timeIntervalSince1970
        let model = loopsPage(fixture, offRun: AutomationRun(startedAt: now - 26 * 3600, endedAt: now - 25 * 3600, result: .needsYou))
        #expect(model.runRows.last?.lastRun?.text == "Asked you")
        try await Preview.render("loops-list-off-asked", size: Self.loopPageSize) {
            AutomationsPage(model: model, actions: Self.noAutomationActions)
        }
    }

    /// Loops whose triggers stopped: an MCP source's failure and a failing metric paused two, GitHub is
    /// retrying another; each says why under its name where it would say where it runs. The selected
    /// one's card says why it paused, with Resume, and the signal waiting.
    @Test func loopsListTriggerProblems() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let model = loopsPage(fixture, problems: [
            "CI health": AutomationTriggerStatus(state: .paused, reason: "Its metric failed 3 readings in a row: exit status 1. Fix it, then resume."),
            "Checkout latency": AutomationTriggerStatus(state: .paused, reason: "Its tracker source failed: the server isn't running. Fix it, then resume.",
                                                        pending: [AutomationEvent(id: "signal:1", title: "p95 alert from the tracing source",
                                                                                  occurredAt: Date().timeIntervalSince1970 - 720)]),
            "Nightly migrations dry run": AutomationTriggerStatus(state: .retrying, reason: "GitHub is rate limiting"),
        ])
        #expect(model.goalRows.first { $0.name == "CI health" }?.note?.hasPrefix("Paused · Its metric failed") == true)
        #expect(model.loopCard?.banner?.title == "Paused" && model.loopCard?.pending.count == 1)
        try await Preview.render("loops-list-problems", size: Self.loopPageSize) {
            AutomationsPage(model: model, actions: Self.noAutomationActions)
        }
    }

    /// New loop's Start from chips keep each name whole and flow onto the next line in a narrow sheet.
    @Test func loopEditorNew() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let vm = fixture.workspace.vm
        try await Preview.render("loop-editor-new", size: CGSize(width: LoopEditorMetrics.width + 80, height: 520)) {
            AutomationEditorSheet(vm: vm, target: .new) {}
                .dialogSheetFrame()
        }
        try await Preview.render("loop-editor-new-chips-narrow", size: CGSize(width: 300, height: 140)) {
            LoopStartFromChips(chosen: "performance") { _ in }
                .padding(SH.Space.l)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.sh.bgRaised)
        }
    }

    @Test func loopCycle() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let model = try loopPage(fixture)
        try await Preview.render("loop-cycle", size: Self.loopPageSize) {
            LoopPage(model: model, runs: nil, tab: .constant(.cycle), actions: LoopPageActions())
        }
    }

    @Test func loopJournal() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let model = try loopPage(fixture)
        try await Preview.render("loop-journal", size: Self.loopPageSize) {
            LoopPage(model: model, runs: nil, tab: .constant(.journal), actions: LoopPageActions())
        }
    }

    @Test func loopPick() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let pick = try #require(LoopPickModel.make(loop: "Checkout latency", cycle: fixture.workspace.vm.loopRecords[fixture.key]?.latest))
        #expect(pick.preselected == "b" && pick.cycle.revision == 5)
        try await Preview.render("loop-pick", size: CGSize(width: LoopPickMetrics.width, height: 620)) {
            LoopPickContent(model: pick, chosen: pick.preselected, words: .constant(""), choose: { _ in }, notNow: {}, build: {},
                            openDesign: { _ in })
                .background(Color.sh.bgWindow)
        }
    }

    @Test func loopEditor() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let vm = fixture.workspace.vm
        try await Preview.render("loop-editor", size: CGSize(width: LoopEditorMetrics.width + 80, height: LoopEditorMetrics.bodyMaxHeight + 260)) {
            AutomationEditorSheet(vm: vm, target: .edit(fixture.key)) {}
                .dialogSheetFrame()
        }
    }

    /// A loop that reads a fictional tracker and team chat through MCP: its metric is a tool's count,
    /// a source polls the chat, steps see the two servers, Suggest runs on a cheaper model and
    /// writes are held to Build.
    static let mcpLoop = LoopSpec(
        goal: "No open bugs older than a week",
        metric: LoopMetricSpec(source: .mcp(LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open","olderThan":"7d"}"#),
                                            path: "total"), unit: "bugs", target: 0),
        signals: [.github(LoopGitHubSignals(issues: true, pullRequests: false, ciFailures: false, alerts: false, filter: "label:bug")),
                  .mcp(LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages",
                                                       arguments: #"{"channel":"bugs","after":"{{since}}"}"#),
                                     items: "messages", id: "ts", intervalSeconds: 300))],
        doneCheck: .metric, afterDone: .keepWatching, mcpServers: ["tracker", "team-chat"], onSlip: true, onSignal: true,
        stepModels: LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low)),
        writes: LoopWritePolicy(steps: [.build], tools: ["team-chat/post_reply"]))

    /// The servers the host lists, with their tools.
    static let mcpServers = [
        HostMCPServer(name: "tracker", kind: .remote, endpoint: "https://tracker.example.com/mcp", status: .connected, tools: 3,
                      toolNames: ["count_issues", "search_issues", "close_issue"]),
        HostMCPServer(name: "team-chat", kind: .remote, endpoint: "https://chat.example.com/mcp", status: .connected, tools: 2,
                      toolNames: ["search_messages", "post_reply"]),
        HostMCPServer(name: "docs", kind: .local, endpoint: "npx docs-mcp", status: .idle),
    ]

    /// Edit Bug triage, a loop on MCP: the MCP tool metric, the chat source among the signals, the
    /// servers steps see, writes, Start on a signal and step models, with the Mac board's rows.
    @Test func loopEditorMCP() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let vm = fixture.workspace.vm
        let space = try #require(vm.state.spaces.first)
        let triage = Automation(name: "Bug triage", prompt: "Triage new bug reports; reply in the thread with what you found.", cwd: space.path,
                                enabled: false, trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")), loop: Self.mcpLoop)
        try await vm.saveAutomation(nil, host: PageHost.localID, draft: RemoteAutomationDraft(
            name: triage.name, prompt: triage.prompt, cwd: triage.cwd, enabled: false,
            settings: AutomationSettings(trigger: triage.trigger), loop: Self.mcpLoop))
        let saved = try #require(vm.state.automations.first { $0.name == "Bug triage" })
        #expect(saved.loop == Self.mcpLoop)
        try await Preview.render("loop-editor-mcp", size: CGSize(width: LoopEditorMetrics.width + 80, height: LoopEditorMetrics.bodyMaxHeight + 260)) {
            AutomationEditorSheet(vm: vm, target: .edit(AutomationKey(host: PageHost.localID, automation: saved.id))) {}
                .dialogSheetFrame()
        }
    }

    /// Each row's page as its popover draws it: an MCP source, the MCP metric, step models, writes.
    @Test func loopEditorPages() async throws {
        _ = NSApplication.shared
        let form = LoopSpecForm(Self.mcpLoop)
        let servers = Self.mcpServers
        let models = ["anthropic/claude-haiku-4-5", "anthropic/claude-sonnet-4-5", "openai/gpt-5"]
        func page<V: View>(_ name: String, height: CGFloat, @ViewBuilder _ content: @escaping (Binding<LoopSpecForm>) -> V) async throws {
            try await Preview.render(name, size: CGSize(width: LoopEditorMetrics.pageWidth, height: height)) {
                LoopPagePopover { content(.constant(form)) }
            }
        }
        try await page("loop-page-source", height: 470) { LoopMCPSourcePage(loop: $0, index: 1, servers: servers) {} }
        try await page("loop-page-source-new", height: 470) { LoopMCPSourcePage(loop: $0, index: nil, servers: []) {} }
        try await page("loop-page-mcp-metric", height: 300) { LoopMCPMetricPage(loop: $0, servers: servers) }
        try await page("loop-page-step-models", height: 280) { LoopStepModelsPage(loop: $0, models: models) }
        try await page("loop-page-writes", height: 260) { LoopWritesPage(loop: $0) }
    }

    /// The loop's page with its MCP sources under Guardrails: one polling, one failing.
    @Test func loopPageSources() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let automation = try #require(fixture.shown.automations.first { $0.id == fixture.latency.id })
        let now = Date().timeIntervalSince1970
        let sources = [LoopSourceStatus(server: "team-chat", tool: "search_messages", lastPolledAt: now - 240, nextPollAt: now + 60, seen: 128),
                       LoopSourceStatus(server: "tracker", tool: "search_issues", lastPolledAt: now - 3600, nextPollAt: now + 300, seen: 42,
                                        failures: 2, problem: "tracker isn't signed in on this Mac")]
        let model = try #require(LoopPageModel.make(key: fixture.key, automation: automation, record: fixture.workspace.vm.loopRecords[fixture.key],
                                                    runCount: 14, canEdit: true, canRun: true, paused: false, hostName: nil, sources: sources))
        #expect(model.sources.map(\.failing) == [false, true])
        try await Preview.render("loop-cycle-sources", size: Self.loopPageSize) {
            LoopPage(model: model, runs: nil, tab: .constant(.cycle), actions: LoopPageActions())
        }
    }

    /// The sidebar with Loops on: Loops in the nav and as a group, Checkout latency's pick in Needs you,
    /// and Bug backlog's Build thread under it.
    @Test func loopsSidebar() async throws {
        let fixture = try await loopFixture()
        defer { fixture.workspace.stop() }
        let workspace = fixture.workspace, vm = workspace.vm
        var state = workspace.server.state
        let space = try #require(state.spaces.first)
        let bugs = try #require(state.automations.first { $0.name == "Bug backlog" })
        var (build, tab) = try await workspace.agent("Bug backlog · Build · Cycle 4", in: space, order: 0, status: .working)
        build.automationOrigin = AutomationOrigin(automationID: bugs.id, loopStep: LoopStepRef(cycleID: UUID(), step: .build))
        build.lastActiveAt = (Date().timeIntervalSince1970 - 840) * 1000
        state.agents.append(build)
        state.tabs.append(tab)
        for index in state.automations.indices where ["Checkout latency", "Bug backlog"].contains(state.automations[index].name) {
            state.automations[index].enabled = true
        }
        try await workspace.server.putState(state)
        try await eventuallyOnMain("the loops to be on") { vm.state.automations.filter(\.enabled).count == 2 }
        vm.toggleRunGroup(SidebarLists.runGroupKey(AutomationKey(host: PageHost.localID, automation: bugs.id)))
        let items = vm.sidebarActivityItems
        #expect(items.contains(.header(.needsYou, count: 1, collapsed: false)), "the pick waits in Needs you")
        try await Preview.render("loops-sidebar", size: CGSize(width: 260, height: 520)) {
            SidebarView(vm: vm).frame(width: 260).background(Color.sh.bgBase)
        }
    }
}
