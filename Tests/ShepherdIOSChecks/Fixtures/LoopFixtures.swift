import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Loops (Studio's; LoopsPhone, LoopPhone, LoopPickPhone, LoopEditorPhone,
// LoopsPad): four Goal loops (Checkout latency waits on your pick in cycle 7, Security merged a PR,
// CI health met its goal and watches, Bug backlog builds in cycle 4) beside Home's automations as Run
// loops. Studio answers each loop's cycles, readings, journal and the day's digest; it changes nothing.
extension FixtureCatalog {
    static var loops: [FixtureScreen] {
        let fleet = LoopFixtureData.fleet()
        let checkout = AutomationKey(host: FixtureData.studio, automation: LoopFixtureData.checkout)
        let settle: @MainActor (MobileApp) async -> Void = { app in
            let store = AutomationsStore.of(app.hosts)
            await store.refresh()
            app.navigator.loopWindow.chosen = checkout
        }
        let detail = MobileRoute.automations(.detail(host: FixtureData.studio, automation: LoopFixtureData.checkout))
        let movingPick = LoopFlowState(), movingDismiss = LoopFlowState()
        return [
            FixtureScreen(name: "loops-list", hosts: fleet, routes: [.home(.automations)], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-uncertain", hosts: LoopFixtureData.fleet(uncertain: true),
                          routes: [.home(.automations), detail], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-uncertain-history", hosts: LoopFixtureData.fleet(uncertain: true),
                          routes: [.home(.automations), detail, .automations(.journal(host: FixtureData.studio, automation: LoopFixtureData.checkout))],
                          tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-detail", hosts: fleet, routes: [.home(.automations), detail], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-pick", hosts: fleet, routes: [.home(.automations), detail],
                          presented: .automations(.pick(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: settle),
            // Two suggestions solved at once: the pick offers both, and the loop's page lists them.
            FixtureScreen(name: "loop-detail-all", hosts: LoopFixtureData.fleet(allSolved: true), routes: [.home(.automations), detail], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-pick-all", hosts: LoopFixtureData.fleet(allSolved: true), routes: [.home(.automations), detail],
                          presented: .automations(.pick(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: settle),
            // Explore and Dismiss, then an option of the second suggestion, each as the host receives it.
            FixtureScreen(name: "loop-suggestions-flow", hosts: LoopFlowState().hosts(LoopFixtureData.fleet()), routes: [.home(.automations), detail],
                          tab: .automations, prepare: { app in
                              await settle(app)
                              await LoopFlowState.exploreAndDismiss(app, checkout)
                          }),
            FixtureScreen(name: "loop-pick-flow", hosts: LoopFlowState().hosts(LoopFixtureData.fleet(allSolved: true)), routes: [.home(.automations), detail],
                          presented: .automations(.pick(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: { app in
                              await settle(app)
                              await LoopFlowState.pickAcross(app, checkout)
                          }),
            // The loop reaches its next cycle with a pick, then a dismissal, open: option and suggestion ids are the same there.
            FixtureScreen(name: "loop-pick-moved-on", hosts: movingPick.hosts(LoopFixtureData.fleet(allSolved: true)), routes: [.home(.automations), detail],
                          presented: .automations(.pick(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: { app in
                              await settle(app)
                              await movingPick.movesOnUnderAPick(app, checkout)
                          }),
            FixtureScreen(name: "loop-dismiss-moved-on", hosts: movingDismiss.hosts(LoopFixtureData.fleet()), routes: [.home(.automations), detail],
                          tab: .automations, prepare: { app in
                              await settle(app)
                              await movingDismiss.movesOnUnderADismissal(app, checkout)
                          }),
            FixtureScreen(name: "loop-journal", hosts: fleet,
                          routes: [.home(.automations), detail, .automations(.journal(host: FixtureData.studio, automation: LoopFixtureData.checkout))],
                          tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-new", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: nil)), tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-edit", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: settle),
            // Bug backlog reads a tracker and team chat through MCP: its editor and each page it pushes.
            FixtureScreen(name: "loop-edit-mcp", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: LoopFixtureData.bugs)),
                          tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-detail-sources", hosts: fleet,
                          routes: [.home(.automations), .automations(.detail(host: FixtureData.studio, automation: LoopFixtureData.bugs))],
                          tab: .automations, prepare: settle),
        ] + pages.map { name, page, loop in
            FixtureScreen(name: "loop-page-\(name)", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: loop)), tab: .automations,
                          prepare: { app in
                              await settle(app)
                              AutomationsStore.of(app.hosts).editorPage = page
                          })
        }
    }

    /// Each page of the Goal loop editor, on the loop it shows best.
    private static let pages: [(String, LoopEditorPage, AutomationID)] = [
        ("metric", .metric, LoopFixtureData.checkout), ("target", .target, LoopFixtureData.checkout), ("done", .done, LoopFixtureData.checkout),
        ("triggers", .triggers, LoopFixtureData.checkout), ("pick", .pick, LoopFixtureData.checkout), ("limits", .limits, LoopFixtureData.checkout),
        ("runs-on", .runsOn, LoopFixtureData.checkout), ("step-models", .stepModels, LoopFixtureData.bugs),
        ("signals", .signals, LoopFixtureData.bugs), ("source", .source(1), LoopFixtureData.bugs),
        ("servers", .servers, LoopFixtureData.bugs), ("writes", .writes, LoopFixtureData.bugs),
    ]
}

enum LoopFixtureData {
    static let checkout = AutomationID(rawValue: "loop-checkout")
    static let security = AutomationID(rawValue: "loop-security")
    static let ci = AutomationID(rawValue: "loop-ci")
    static let bugs = AutomationID(rawValue: "loop-bugs")
    static let nightly = AutomationID(rawValue: "auto-nightly")
    static let buildStep = AgentID(rawValue: "agent-bugs-build")
    static let solutionsStep = AgentID(rawValue: "agent-checkout-solutions")
    static let suggestStep = AgentID(rawValue: "agent-checkout-suggest")
    static let daily = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0"))
    static let weekdays = AutomationTrigger.schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0"))

    static func spec(_ goal: String, _ source: LoopMetricSpec.Source, unit: String, target: Double,
                     better: LoopMetricSpec.Direction = .lower) -> LoopSpec {
        LoopSpec(goal: goal, metric: LoopMetricSpec(source: source, unit: unit, better: better, target: target),
                 doneCheck: .metric, afterDone: .keepWatching, onSlip: true)
    }

    /// Bug backlog's MCP side: a source polling team chat, the two servers its steps see, Suggest on a
    /// cheaper model, writes held to Build.
    static var bugsSpec: LoopSpec {
        var loop = spec("Under 20 open", .githubCount(query: "is:issue is:open label:bug"), unit: "", target: 20)
        loop.signals = [.github(.all), .mcp(LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages",
                                                                             arguments: #"{"channel":"bugs","after":"{{since}}"}"#),
                                                          items: "messages", id: "ts"))]
        loop.mcpServers = ["tracker", "team-chat"]
        loop.onSignal = true
        loop.stepModels = LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low))
        loop.writes = LoopWritePolicy(steps: [.build], tools: ["team-chat/post_reply"])
        return loop
    }

    /// Home's fleet with Studio's four Goal loops and a nightly Run loop.
    /// `allSolved`: Checkout latency explored every suggestion, so its pick spans two.
    static func fleet(allSolved: Bool = false, uncertain: Bool = false) -> [FixtureHostData] {
        let now = Date().timeIntervalSince1970
        let space = HomeFixtureData.hiddenSpace
        let settings = FixtureData.hostSettings()
        var attempts = allSolved ? solvedAcross(self.records(now: now)) : self.records(now: now)
        if uncertain {
            let step = LoopStepRecord(step: .suggest, agentID: suggestStep, state: .failed, startedAt: now - 300,
                                      endedAt: now - 250, failure: "Kestrel took too long.",
                                      startup: .init(phase: .failed, recovery: .signIn, engine: .kestrel))
            attempts[checkout]?.cycles = [LoopCycle(number: 8, startedAt: now - 300, phase: .suggesting, steps: [step])]
        }
        let records = attempts
        return HomeFixtureData.fleet().map { host in
            var host = host
            guard host.id == FixtureData.studio else { return host }
            host.hostSettings = settings
            var build = FixtureData.agent(buildStep, "Bug backlog · Build · Cycle 4", .working, space: space)
            build.automationOrigin = AutomationOrigin(automationID: bugs, trigger: "Build · Cycle 4",
                                                      loopStep: LoopStepRef(cycleID: records[bugs]!.cycles.last!.id, step: .build))
            host.state.agents.append(build)
            if uncertain {
                host.state.agents.append(FixtureData.agent(suggestStep, "Checkout latency · Suggest", .idle, space: space))
            }
            host.state.automations = [
                Automation(id: checkout, name: "Checkout latency", prompt: "Make checkout fast without changing what it charges.",
                           cwd: "/Users/dev/acme-web", trigger: weekdays,
                           loop: spec("p95 under 300 ms", .command("scripts/bench-checkout.sh --p95"), unit: "ms", target: 300)),
                Automation(id: security, name: "Security", prompt: "Close high and critical advisories with the smallest fix.",
                           cwd: "/Users/dev/acme-web", trigger: daily,
                           loop: spec("No high alerts", .githubCount(query: "is:open severity:high"), unit: "", target: 0)),
                Automation(id: ci, name: "CI health", prompt: "Keep the default branch green.", cwd: "/Users/dev/acme-web", trigger: daily,
                           loop: spec("Main green", .ci(workflow: "ci.yml", measure: .passRate, runs: 20), unit: "%", target: 95, better: .higher)),
                Automation(id: bugs, name: "Bug backlog", prompt: "Fix the newest, most reacted bugs first.", cwd: "/Users/dev/acme-api",
                           trigger: daily, loop: bugsSpec),
                Automation(id: nightly, name: "Nightly migrations dry run", prompt: "Run every migration against a copy of prod.",
                           cwd: "/Users/dev/acme-api", trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=2;BYMINUTE=0"))),
            ] + host.state.automations
            let earlier = host.reply
            let digest = LoopDigest(day: "2026-09-24", builtAt: now - 3 * 3600, items: [
                LoopDigest.Item(automationID: checkout, name: "Latency", metric: 412, change: -6, unit: "ms", cycles: 1, picksWaiting: 1),
                LoopDigest.Item(automationID: security, name: "Security", cycles: 1, prsMerged: 1),
                LoopDigest.Item(automationID: bugs, name: "Bug backlog", metric: 34, change: -2, cycles: 1, prsOpened: 0),
            ])
            host.reply = { request in
                if case .hostInventory(let id, .mcp) = request {
                    return .hostInventory(id: id, result: .mcp(HostMCPInventory(servers: [
                        HostMCPServer(name: "tracker", kind: .remote, endpoint: "https://tracker.example.com/mcp", status: .connected, tools: 3,
                                      toolNames: ["count_issues", "search_issues", "close_issue"]),
                        HostMCPServer(name: "team-chat", kind: .remote, endpoint: "https://chat.example.com/mcp", status: .connected, tools: 2,
                                      toolNames: ["search_messages", "post_reply"]),
                    ], configPath: "~/.pi/agent/mcp.json")))
                }
                guard case .automation(let id, let automation, let command) = request else { return earlier?(request) }
                let record = records[automation]
                switch command {
                case .cycles: return .automationResult(id: id, result: .cycles(record?.cycles ?? []))
                case .readings: return .automationResult(id: id, result: .readings(record?.readings ?? []))
                case .journal: return .automationResult(id: id, result: .journal(LoopJournalPage(entries: record?.journal ?? [])))
                case .digest: return .automationResult(id: id, result: .digest(digest))
                case .status:
                    // Bug backlog's chat source, polled 4m ago.
                    let sources = automation == bugs ? [
                        LoopSourceStatus(server: "team-chat", tool: "search_messages", lastPolledAt: now - 240, nextPollAt: now + 60, seen: 128),
                    ] : nil
                    return .automationResult(id: id, result: .status(AutomationTriggerStatus(state: .active, nextRunAt: now + 9 * 3600, sources: sources)))
                case .runs: return earlier?(request) ?? .automationResult(id: id, result: .runs([]))
                default: return earlier?(request)
                }
            }
            return host
        }
    }

    /// Checkout latency with its second suggestion solved too: a pick across both.
    private static func solvedAcross(_ records: [AutomationID: Record]) -> [AutomationID: Record] {
        var records = records
        guard var cycle = records[checkout]?.cycles.popLast() else { return records }
        cycle.suggestions[1].state = .solved
        cycle.options += [
            LoopOption(id: "batch-a", suggestionID: "batch", letter: "A", title: "One query for the cart", summary: "Drops a round trip; a larger query.",
                       scope: "2 files", risk: "low", expect: "−20 to −30 ms", recommended: true),
            LoopOption(id: "batch-b", suggestionID: "batch", letter: "B", title: "Check stock at payment", summary: "Faster carts; a late sold-out notice.",
                       scope: "6 files", risk: "high", expect: "−40 ms"),
        ]
        records[checkout]?.cycles.append(cycle)
        return records
    }

    struct Record {
        var cycles: [LoopCycle]
        var readings: [LoopReading]
        var journal: [LoopJournalEntry]
    }

    static func records(now: Double) -> [AutomationID: Record] {
        let day = 86_400.0
        let hour = 3600.0
        // Checkout latency: 30 days easing from 468 to 412 ms, PR #302 merged 12 days ago and #311 3 days ago.
        let latency = (0..<30).map { index -> LoopReading in
            let at = now - Double(30 - index) * day
            let drift = 468 - Double(index) * 1.6 - (index > 17 ? 8 : 0) - (index > 26 ? 10 : 0)
            return LoopReading(at: at, value: (drift + Double((index * 7) % 5) - 2).rounded())
        } + [LoopReading(at: now - hour, value: 412)]
        let tax = LoopSuggestion(id: "tax", title: "Cache tax rates", evidence: ["trace 4f2a: tax service 251 ms of 412 ms"],
                                 impact: "The tax service is called on every cart update; 61% of p95 time waits on it.", confidence: .high, state: .solved)
        let started = now - 2 * hour
        let picking = LoopCycle(id: UUID(uuidString: "C7000000-0000-4000-8000-000000000007")!, number: 7, revision: 4, trigger: "on schedule",
            startedAt: started, phase: .picking,
            steps: [LoopStepRecord(step: .suggest, agentID: suggestStep, state: .done, startedAt: started, endedAt: started + 240, tokens: 81_000),
                    LoopStepRecord(step: .solutions, agentID: solutionsStep, suggestionID: "tax", state: .done, startedAt: started + 300,
                                   endedAt: started + 960, tokens: 240_000)],
            suggestions: [tax,
                          LoopSuggestion(id: "batch", title: "Batch inventory checks", impact: "Two round trips per cart", state: .open),
                          LoopSuggestion(id: "edge", title: "Move pricing to the edge", impact: "Out of scope", state: .open)],
            options: [
                LoopOption(id: "a", suggestionID: "tax", letter: "A", title: "Precompute at deploy",
                           summary: "Fastest, but rates can be a day stale and it needs a nightly job.", scope: "5 files", risk: "medium",
                           expect: "−90 to −110 ms"),
                LoopOption(id: "b", suggestionID: "tax", letter: "B", title: "In-memory cache, 10 min",
                           summary: "Small and easy to revert. Cold pods still pay the first call.", scope: "3 files", risk: "low",
                           expect: "−70 to −90 ms", recommended: true),
                LoopOption(id: "c", suggestionID: "tax", letter: "C", title: "Show the total while tax loads",
                           summary: "Feels instant, but p95 barely moves. A visible change.", scope: "4 files", risk: "low",
                           designRef: "checkout-total"),
            ], tokens: 321_000)
        func merged(_ number: Int, cycle: Int, at: Double, lesson: String, before: Double, after: Double) -> LoopCycle {
            LoopCycle(number: cycle, revision: 9, startedAt: at - 2 * day, endedAt: at + day, phase: .done,
                      steps: [LoopStepRecord(step: .reflect, state: .done, startedAt: at + 3600, endedAt: at + 4000)],
                      pullRequestURL: "https://github.com/acme/web/pull/\(number)", prState: .merged, prChangedAt: at,
                      reflection: LoopReflection(outcome: .helped, lesson: lesson, goalMet: false, before: before, after: after))
        }
        let checkoutCycles = [
            merged(302, cycle: 5, at: now - 12 * day, lesson: "Batching inventory checks removed two round trips.", before: 465, after: 444),
            merged(311, cycle: 6, at: now - 3 * day, lesson: "Per-region lookups dominate p95; caching them pays off.", before: 456, after: 418),
            picking,
        ]
        let journal = [
            LoopJournalEntry(at: started + 960, kind: .suggestion, cycle: 7, text: "3 options ready for \u{201C}Cache tax rates\u{201D}",
                             detail: "Solutions thread · 11m · recommends B"),
            LoopJournalEntry(at: started + 240, kind: .suggestion, cycle: 7, text: "3 suggestions", detail: "Suggest thread · read the metric, 4 traces and issues #288 and #301"),
            LoopJournalEntry(at: started, kind: .cycleStarted, cycle: 7, text: "Cycle 7 started on schedule", detail: "Reading: 412 ms"),
            LoopJournalEntry(at: now - day - 2 * hour, kind: .lesson, cycle: 6, text: "Per-region lookups dominate p95; caching them pays off.",
                             detail: "helped, −38 ms"),
            LoopJournalEntry(at: now - 3 * day, kind: .prMerged, cycle: 6, text: "PR #311 merged by you", detail: "Precompute shipping zones · 3 files"),
            LoopJournalEntry(at: now - 4 * day, kind: .dismissal, cycle: 6, text: "You dismissed \u{201C}Drop the duplicate address validation\u{201D}",
                             detail: "\u{201C}Needed for Apple Pay\u{201D}"),
            LoopJournalEntry(at: now - 10 * day, kind: .note, text: "Don’t touch the payment SDK until the Q1 upgrade.", pinned: true),
        ]
        let securityCycle = LoopCycle(number: 3, startedAt: now - 9 * hour, endedAt: now - 3 * hour, phase: .done,
                                      pullRequestURL: "https://github.com/acme/web/pull/312", prState: .merged, prChangedAt: now - 3 * hour)
        let ciCycle = LoopCycle(number: 2, startedAt: now - 3 * day, endedAt: now - 2 * day, phase: .done,
                                reflection: LoopReflection(outcome: .helped, lesson: "Retrying the flaky upload test hid a race.", goalMet: true))
        let bugsCycle = LoopCycle(id: UUID(uuidString: "C4000000-0000-4000-8000-000000000004")!, number: 4, revision: 6, startedAt: now - 5 * hour,
                                  phase: .building,
                                  steps: [LoopStepRecord(step: .suggest, state: .done, startedAt: now - 5 * hour, endedAt: now - 5 * hour + 180),
                                          LoopStepRecord(step: .solutions, state: .done, startedAt: now - 4.8 * hour, endedAt: now - 4.6 * hour),
                                          LoopStepRecord(step: .build, agentID: buildStep, state: .running, startedAt: now - 14 * 60)],
                                  pick: LoopPick(optionID: "a", by: .person, at: now - 20 * 60))
        return [
            checkout: Record(cycles: checkoutCycles, readings: latency, journal: journal),
            security: Record(cycles: [securityCycle], readings: [LoopReading(at: now - 3 * hour, value: 1)], journal: []),
            ci: Record(cycles: [ciCycle], readings: [LoopReading(at: now - hour, value: 97)], journal: []),
            bugs: Record(cycles: [bugsCycle], readings: [LoopReading(at: now - hour, value: 34)], journal: []),
        ]
    }
}

/// Checkout latency's cycle as its host would move it: takes explore, dismiss and pick, and answers the next read with the result.
private final class LoopFlowState: @unchecked Sendable {
    private let lock = NSLock()
    private var cycles: [LoopCycle]?

    func hosts(_ fleet: [FixtureHostData]) -> [FixtureHostData] {
        fleet.map { host in
            var host = host
            guard host.id == FixtureData.studio else { return host }
            let earlier = host.reply
            host.reply = { [self] request in
                let reply = earlier?(request)
                guard case .automation(let id, LoopFixtureData.checkout, .cycles) = request, case .automationResult(_, .cycles(let first))? = reply else { return reply }
                return lock.withLock {
                    if cycles == nil { cycles = first }
                    return .automationResult(id: id, result: .cycles(cycles ?? first))
                }
            }
            host.accepts = { [self] request in
                guard case .automation(let id, LoopFixtureData.checkout, let command) = request else { return nil }
                return lock.withLock {
                    guard var cycle = cycles?.popLast() else { return nil }
                    switch command {
                    case .explore(cycle.id, cycle.revision, let suggestion):
                        cycle.suggestions[cycle.suggestions.firstIndex { $0.id == suggestion }!].state = .exploring
                    case .dismiss(cycle.id, cycle.revision, let suggestion, let reason):
                        let index = cycle.suggestions.firstIndex { $0.id == suggestion }!
                        cycle.suggestions[index].state = .dismissed
                        cycle.suggestions[index].dismissReason = reason
                    case .pick(cycle.id, cycle.revision, let option, _):
                        cycle.phase = .building
                        cycle.pick = LoopPick(optionID: option, by: .person, at: Date().timeIntervalSince1970)
                    default:
                        cycles?.append(cycle)
                        return nil
                    }
                    cycle.revision += 1
                    cycles?.append(cycle)
                    return .automationResult(id: id, result: .ok)
                }
            }
            return host
        }
    }

    @MainActor private static var sent: [RemoteAutomationRequest] {
        (FixtureHost.running(FixtureData.studio)?.accepted ?? []).compactMap { if case .automation(_, _, let command) = $0 { command } else { nil } }
    }

    @MainActor static func exploreAndDismiss(_ app: MobileApp, _ key: AutomationKey) async {
        typealias T = TriggerFlowCheck
        T.A.enableAccessibility()
        let store = AutomationsStore.of(app.hosts)
        await FixtureCheck.wait("the cycle's suggestions", seconds: 15) { T.element("Batch inventory checks", prefix: true) != nil }
        guard let first = store.loops[key]?.latest else { return T.check(false, "the cycle was read") }
        await T.press("Batch inventory checks", prefix: true)
        await FixtureCheck.wait("the suggestion to be explored", seconds: 15) {
            store.loops[key]?.latest?.suggestions[1].state == .exploring && !store.busy.contains(key)
        }
        let row = T.element("Move pricing to the edge", prefix: true)
        let action = row?.accessibilityCustomActions?.first { $0.name.hasPrefix("Dismiss Suggestion") }
        T.check(action?.actionHandler?(action!) == true, "a suggestion offers Dismiss")
        try? await Task.sleep(for: .seconds(1))
        await T.press("Dismiss")
        await FixtureCheck.wait("the suggestion to be dismissed", seconds: 15) { store.loops[key]?.latest?.suggestions[2].state == .dismissed }
        T.check(sent == [.explore(cycleID: first.id, revision: first.revision, suggestionID: "batch"),
                         .dismiss(cycleID: first.id, revision: first.revision + 1, suggestionID: "edge", reason: nil)],
                "the host took Explore then Dismiss, each at the revision shown: \(sent)")
        await FixtureCheck.wait("the page to say so", seconds: 8) {
            T.element("Batch inventory checks, Two round trips per cart, Solving", prefix: true) != nil
                && T.element("Move pricing to the edge, Out of scope, Dismissed", prefix: true) != nil
        }
    }

    /// The host's record of the cycle changes: the same one again, or the next, which waits on the same options.
    private func change(toNext: Bool) {
        lock.withLock {
            guard var cycle = cycles?.popLast() else { return }
            if toNext {
                cycle.id = UUID()
                cycle.number += 1
                cycle.revision = 1
            } else {
                cycle.revision += 1
            }
            cycles?.append(cycle)
        }
    }

    @MainActor func movesOnUnderAPick(_ app: MobileApp, _ key: AutomationKey) async {
        typealias T = TriggerFlowCheck
        T.A.enableAccessibility()
        let store = AutomationsStore.of(app.hosts)
        await FixtureCheck.wait("the options", seconds: 15) { T.element("Option A, Precompute at deploy") != nil }
        guard let first = store.loops[key]?.latest else { return T.check(false, "the cycle was read") }
        await T.press("Option A, Precompute at deploy")
        await FixtureCheck.wait("the choice", seconds: 8) { T.element("Build A") != nil }

        change(toNext: false)
        await store.loadLoop(key)
        try? await Task.sleep(for: .milliseconds(500))
        T.check(store.loops[key]?.latest?.revision == first.revision + 1 && T.element("Build A") != nil && T.element(LoopPickModel.movedOn) == nil,
                "the same cycle read again keeps the choice")

        change(toNext: true)
        await store.loadLoop(key)
        await FixtureCheck.wait("the sheet to say the loop moved on", seconds: 8) { T.element(LoopPickModel.movedOn, prefix: true) != nil }
        T.check(T.element("Build A") == nil && T.element("Build B") != nil, "the choice is dropped for the new cycle's recommendation")
        guard let next = store.loops[key]?.latest else { return T.check(false, "the next cycle was read") }
        await T.press("Build B")
        await FixtureCheck.wait("the pick to be taken", seconds: 15) { app.navigator.presented == nil }
        T.check(next.id != first.id && Self.sent == [.pick(cycleID: next.id, revision: 1, optionID: "b", text: nil)],
                "only the new cycle's own option is sent: \(Self.sent)")
    }

    @MainActor func movesOnUnderADismissal(_ app: MobileApp, _ key: AutomationKey) async {
        typealias T = TriggerFlowCheck
        T.A.enableAccessibility()
        let store = AutomationsStore.of(app.hosts)
        func field() -> UITextField? {
            func find(_ view: UIView) -> UITextField? { view as? UITextField ?? view.subviews.lazy.compactMap(find).first }
            return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).lazy.compactMap(find).first
        }
        func openDismissal() async {
            await FixtureCheck.wait("the suggestion", seconds: 15) { T.element("Move pricing to the edge", prefix: true) != nil }
            let action = T.element("Move pricing to the edge", prefix: true)?.accessibilityCustomActions?.first { $0.name.hasPrefix("Dismiss Suggestion") }
            T.check(action.map { $0.actionHandler?($0) == true } ?? false, "a suggestion offers Dismiss")
            await FixtureCheck.wait("the reason's field", seconds: 8) { field()?.window != nil }
            try? await Task.sleep(for: .seconds(1))
        }
        await openDismissal()
        guard let first = store.loops[key]?.latest, let typed = field() else { return T.check(false, "the dismissal opened") }
        typed.becomeFirstResponder()
        typed.insertText("Too early for the edge")
        try? await Task.sleep(for: .milliseconds(500))
        T.check(typed.text == "Too early for the edge", "a reason is typed")

        change(toNext: true)
        await store.loadLoop(key)
        await FixtureCheck.wait("the dismissal to close", seconds: 8) { field() == nil }
        T.check(Self.sent.isEmpty, "nothing was sent for the cycle that ended: \(Self.sent)")

        await openDismissal()
        T.check(field()?.text?.isEmpty != false, "the next cycle's reason starts empty: \(field()?.text ?? "")")
        guard let next = store.loops[key]?.latest else { return T.check(false, "the next cycle was read") }
        await T.press("Dismiss")
        await FixtureCheck.wait("the suggestion to be dismissed", seconds: 15) { store.loops[key]?.latest?.suggestions[2].state == .dismissed }
        T.check(next.id != first.id && Self.sent == [.dismiss(cycleID: next.id, revision: 1, suggestionID: "edge", reason: nil)],
                "the old reason is not sent for the new cycle: \(Self.sent)")
    }

    @MainActor static func pickAcross(_ app: MobileApp, _ key: AutomationKey) async {
        typealias T = TriggerFlowCheck
        T.A.enableAccessibility()
        let store = AutomationsStore.of(app.hosts)
        await FixtureCheck.wait("both suggestions' options", seconds: 15) {
            T.element("Option A, Precompute at deploy") != nil && T.element("Option B, Check stock at payment") != nil
        }
        guard let first = store.loops[key]?.latest else { return T.check(false, "the cycle was read") }
        await T.press("Option A, One query for the cart, recommended")
        await T.press("Build A")
        await FixtureCheck.wait("the pick to be taken and the sheet to close", seconds: 15) {
            store.loops[key]?.latest?.phase == .building && app.navigator.presented == nil
        }
        T.check(sent == [.pick(cycleID: first.id, revision: first.revision, optionID: "batch-a", text: nil)],
                "the host took the second suggestion's option: \(sent)")
    }
}
