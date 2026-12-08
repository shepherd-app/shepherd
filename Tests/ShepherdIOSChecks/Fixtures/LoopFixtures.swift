import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Loops (Settings ▸ Experiments ▸ Loops on Studio; LoopsPhone, LoopPhone, LoopPickPhone, LoopEditorPhone,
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
            store.chosen = checkout
        }
        let detail = MobileRoute.automations(.detail(host: FixtureData.studio, automation: LoopFixtureData.checkout))
        return [
            FixtureScreen(name: "loops-list", hosts: fleet, routes: [.home(.automations)], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-detail", hosts: fleet, routes: [.home(.automations), detail], tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-pick", hosts: fleet, routes: [.home(.automations), detail],
                          presented: .automations(.pick(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-journal", hosts: fleet,
                          routes: [.home(.automations), detail, .automations(.journal(host: FixtureData.studio, automation: LoopFixtureData.checkout))],
                          tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-new", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: nil)), tab: .automations, prepare: settle),
            FixtureScreen(name: "loop-edit", hosts: fleet, routes: [.home(.automations)],
                          presented: .automations(.edit(host: FixtureData.studio, automation: LoopFixtureData.checkout)),
                          tab: .automations, prepare: settle),
        ]
    }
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

    /// Home's fleet with Loops on at Studio, its four Goal loops and a nightly Run loop.
    static func fleet() -> [FixtureHostData] {
        let now = Date().timeIntervalSince1970
        let space = HomeFixtureData.hiddenSpace
        var settings = FixtureData.hostSettings()
        settings.loopsEnabled = true
        let records = self.records(now: now)
        return HomeFixtureData.fleet().map { host in
            var host = host
            guard host.id == FixtureData.studio else { return host }
            host.hostSettings = settings
            var build = FixtureData.agent(buildStep, "Bug backlog · Build · Cycle 4", .working, space: space)
            build.automationOrigin = AutomationOrigin(automationID: bugs, trigger: "Build · Cycle 4",
                                                      loopStep: LoopStepRef(cycleID: records[bugs]!.cycles.last!.id, step: .build))
            host.state.agents.append(build)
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
                           trigger: daily, loop: spec("Under 20 open", .githubCount(query: "is:issue is:open label:bug"), unit: "", target: 20)),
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
                guard case .automation(let id, let automation, let command) = request else { return earlier?(request) }
                let record = records[automation]
                switch command {
                case .cycles: return .automationResult(id: id, result: .cycles(record?.cycles ?? []))
                case .readings: return .automationResult(id: id, result: .readings(record?.readings ?? []))
                case .journal: return .automationResult(id: id, result: .journal(LoopJournalPage(entries: record?.journal ?? [])))
                case .digest: return .automationResult(id: id, result: .digest(digest))
                case .status: return .automationResult(id: id, result: .status(AutomationTriggerStatus(state: .active, nextRunAt: now + 9 * 3600)))
                case .runs: return earlier?(request) ?? .automationResult(id: id, result: .runs([]))
                default: return earlier?(request)
                }
            }
            return host
        }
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
