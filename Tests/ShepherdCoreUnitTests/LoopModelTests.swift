import Foundation
import Testing
import ShepherdCore

/// Loops add an optional `loop` section to `Automation`: a record without one is a Run loop and
/// must read and write exactly as before Loops, and a Goal loop must not stop an older reader.
@Suite("Loop model")
struct LoopModelTests {
    /// `state.json`'s automations as `nightly` (58df10474) wrote them, keys sorted: a manual watcher,
    /// a GitHub-triggered automation with every setting off its default, and a Project's.
    static let nightlyAutomations = #"""
    [{"cwd":"\/r","deleteAfterRun":false,"enabled":true,"id":"a-manual","name":"watch CI","prompt":"Watch CI\nReport \"red\""},{"agentID":"ag","authorGate":"anyone","cwd":"~\/r","deleteAfterRun":true,"destination":{"agentID":"t","type":"thread"},"enabled":false,"id":"a-sched","limits":{"maxConcurrent":0,"maxPerDay":3},"model":"anthropic\/claude","name":"nightly","prompt":"p","serviceTier":"fast","thinking":"high","trigger":{"triggers":[{"authors":[],"events":["issueLabeled"],"labels":["shepherd"],"repo":"acme\/app"}],"type":"github"},"workspace":"local"},{"cwd":"\/r","deleteAfterRun":false,"enabled":true,"id":"a-proj","name":"proj","projectID":"11111111-1111-4111-8111-111111111111","prompt":"p"}]
    """#

    /// An `AutomationOrigin` as `nightly` wrote it on a run's thread.
    static let nightlyOrigin = #"{"automationID":"a","eventID":"e","trigger":"t","triggerURL":"u"}"#

    static let sorted: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    @Test func nightlyAutomationsReadAsRunLoopsAndWriteBackByteForByte() throws {
        let automations = try JSONDecoder().decode([Automation].self, from: Data(Self.nightlyAutomations.utf8))
        #expect(automations.count == 3)
        #expect(automations.allSatisfy { $0.loop == nil && !$0.isGoalLoop }, "a missing loop section is a Run loop")
        #expect(automations.map(\.isTriggered) == [false, true, false], "a manual watcher still starts at launch")
        #expect(String(decoding: try Self.sorted.encode(automations), as: UTF8.self) == Self.nightlyAutomations)
    }

    @Test func aRunLoopsOriginWritesBackByteForByte() throws {
        let origin = try JSONDecoder().decode(AutomationOrigin.self, from: Data(Self.nightlyOrigin.utf8))
        #expect(origin.loopStep == nil)
        #expect(String(decoding: try Self.sorted.encode(origin), as: UTF8.self) == Self.nightlyOrigin)
    }

    static let spec = LoopSpec(
        goal: "p95 of scripts/bench-checkout.sh under 300 ms",
        metric: LoopMetricSpec(source: .command("scripts/bench-checkout.sh --p95"), unit: "ms", better: .lower, target: 300,
                               intervalSeconds: 1800, slipPercent: 7.5),
        signals: [.github(LoopGitHubSignals(issues: true, pullRequests: false, ciFailures: true, alerts: false, filter: "label:perf")),
                  .command("npm audit --json")],
        steps: LoopStepNotes(suggest: "Look at the slowest queries first.", build: "Add a benchmark."),
        doneCheck: .command("scripts/check-p95.sh"), afterDone: .keepWatching, pick: .recommended, explore: .all,
        budget: LoopBudget(cyclesPerDay: 12, openPRs: 3, tokensPerCycle: 2_000_000, stepSeconds: 3600),
        placement: .mac(hostID: UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!), mcpServers: ["sentry"],
        onSlip: true, continues: true)

    @Test(arguments: [
        spec,
        LoopSpec(goal: "Ship the onboarding redesign"),
        LoopSpec(goal: "CI green", metric: LoopMetricSpec(source: .ci(workflow: "ci.yml", measure: .medianDuration, runs: 30), target: 600),
                 placement: .auto),
        LoopSpec(goal: "Fewer bugs", metric: LoopMetricSpec(source: .githubCount(query: "is:issue label:bug"), better: .lower, target: 10)),
        LoopSpec(goal: "Conversion up", metric: LoopMetricSpec(source: .agent(description: "Checkout conversion"), better: .higher, target: 3.5)),
        LoopSpec(goal: "Bugs reported in chat get a fix",
                 metric: LoopMetricSpec(source: .mcp(LoopMCPCall(server: "tracker", tool: "count_issues", arguments: #"{"state":"open"}"#), path: "total"), target: 10),
                 signals: [.github(.all), .mcp(LoopMCPSource(call: LoopMCPCall(server: "team-chat", tool: "search_messages", arguments: #"{"since":"{{since}}"}"#),
                                                             items: "messages", id: "ts", intervalSeconds: 120))],
                 mcpServers: ["team-chat", "tracker"], onSignal: true,
                 stepModels: LoopStepModels(suggest: LoopStepModel(model: "anthropic/claude-haiku-4-5", thinking: .low), build: LoopStepModel(thinking: .high)),
                 writes: LoopWritePolicy(steps: [.build], tools: ["team-chat/post_reply"])),
    ])
    func aLoopSpecRoundTrips(_ spec: LoopSpec) throws {
        #expect(try JSONDecoder().decode(LoopSpec.self, from: JSONEncoder().encode(spec)) == spec)
        var automation = Automation(name: "Checkout latency", prompt: "Make checkout fast", cwd: "/r")
        automation.loop = spec
        let decoded = try JSONDecoder().decode(Automation.self, from: JSONEncoder().encode(automation))
        #expect(decoded == automation && decoded.isGoalLoop)
    }

    @Test func theMetricSetsTheDefaultsThatDependOnIt() {
        let plain = LoopSpec(goal: "g")
        #expect(plain.doneCheck == .agent && plain.afterDone == .stop && !plain.onSlip && plain.pick == .ask && plain.explore == .top)
        let measured = LoopSpec(goal: "g", metric: LoopMetricSpec(source: .command("x"), target: 1))
        #expect(measured.doneCheck == .metric && measured.afterDone == .keepWatching && measured.onSlip)
        #expect(LoopBudget.default == LoopBudget(cyclesPerDay: 6, openPRs: 2, tokensPerCycle: 4_000_000, stepSeconds: 7200))
        #expect(plain.placement == .thisMac)
    }

    /// A section with only a goal reads with every default; unknown values a newer build writes
    /// read as safe ones instead of failing.
    @Test func aSparseOrNewerLoopSectionReadsWithDefaults() throws {
        let sparse = try JSONDecoder().decode(LoopSpec.self, from: Data(#"{"goal":"g"}"#.utf8))
        #expect(sparse == LoopSpec(goal: "g"))
        let newer = try JSONDecoder().decode(LoopSpec.self, from: Data(#"""
        {"goal":"g","pick":"vote","explore":"deep","afterDone":"archive","placement":{"type":"cloud"},
         "signals":[{"type":"slack","channel":"x"},{"type":"command","command":"ls"}],"doneCheck":{"type":"llmJudge"}}
        """#.utf8))
        #expect(newer.pick == .ask && newer.explore == .top && newer.afterDone == .stop && newer.placement == .thisMac)
        #expect(newer.signals == [.command("ls")] && newer.doneCheck == .agent)
    }

    /// A loop without the MCP-era fields writes none of them (`thisBuildWritesTheGoalLoopWorkspace` holds the bytes);
    /// a damaged MCP piece drops alone, as any piece a newer build wrote does.
    @Test func mcpFieldsAreWrittenOnlyWhenSetAndADamagedOneDropsAlone() throws {
        let plain = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(LoopSpec(goal: "g"))) as? [String: Any])
        #expect(plain["onSignal"] == nil && plain["stepModels"] == nil && plain["writes"] == nil)
        let damaged = try JSONDecoder().decode(LoopSpec.self, from: Data(#"""
        {"goal":"g","onSignal":true,"signals":[{"type":"mcp","mcp":{"items":"x"}},{"type":"command","command":"ls"}],
         "writes":{"steps":["build","teleport"]},"stepModels":{"suggest":{"model":"m","thinking":"galaxy"}}}
        """#.utf8))
        #expect(damaged.signals == [.command("ls")] && damaged.onSignal)
        #expect(damaged.writes == LoopWritePolicy(steps: [.build], tools: []), "an unknown step is dropped")
        #expect(damaged.stepModels.suggest == LoopStepModel(model: "m"), "an unknown thinking level reads as the loop's")
        // An older reader's metric decoder throws on a source it doesn't know: the metric drops, the loop stays.
        let unknownMetric = try JSONDecoder().decode(LoopSpec.self, from: Data(#"{"goal":"g","metric":{"source":{"type":"telepathy"},"target":1}}"#.utf8))
        #expect(unknownMetric.metric == nil && unknownMetric.goal == "g")
    }

    @Test func anUnreadableLoopSectionLeavesARunLoopNotAFailedWorkspace() throws {
        let json = #"{"id":"a","name":"n","prompt":"p","cwd":"/r","enabled":true,"loop":{"goal":7}}"#
        let automation = try JSONDecoder().decode(Automation.self, from: Data(json.utf8))
        #expect(automation.loop == nil)
    }

    /// A Goal loop's step thread is marked on its origin, and the mark round-trips.
    @Test func aStepThreadsOriginRoundTrips() throws {
        let origin = AutomationOrigin(automationID: AutomationID(rawValue: "a"), trigger: "Metric slipped",
                                      loopStep: LoopStepRef(cycleID: UUID(), step: .solutions, suggestionID: "s1"))
        #expect(try JSONDecoder().decode(AutomationOrigin.self, from: JSONEncoder().encode(origin)) == origin)
    }

    @Test func cyclesAndJournalEntriesRoundTrip() throws {
        let cycle = LoopCycle(number: 7, revision: 4, trigger: "Metric slipped", startedAt: 10, phase: .picking,
                              steps: [LoopStepRecord(step: .suggest, agentID: AgentID(rawValue: "a"), state: .done, startedAt: 10, endedAt: 20, tokens: 900),
                                      LoopStepRecord(step: .solutions, suggestionID: "s1", state: .failed, startedAt: 20, failure: "budget")],
                              suggestions: [LoopSuggestion(id: "s1", title: "Cache tax rates", evidence: ["https://x"], impact: "−80 ms",
                                                           confidence: .high, state: .solved)],
                              options: [LoopOption(id: "o2", suggestionID: "s1", letter: "B", title: "In-memory LRU", pros: ["fast"],
                                                   cons: ["memory"], scope: "2 files", risk: "low", expect: "288 ms", designRef: "d1", recommended: true)],
                              pick: LoopPick(optionID: "o2", by: .auto, at: 30), pullRequestURL: "https://github.com/acme/app/pull/318",
                              prState: .merged, reflection: LoopReflection(outcome: .helped, lesson: "DB round-trips dominate p95.",
                                                                           goalMet: true, before: 412, after: 288), tokens: 1_200_000)
        #expect(try JSONDecoder().decode(LoopCycle.self, from: JSONEncoder().encode(cycle)) == cycle)
        let entry = LoopJournalEntry(at: 1, kind: .lesson, cycle: 7, text: "Caching paid off", detail: "p95 412 → 288", pinned: true)
        #expect(try JSONDecoder().decode(LoopJournalEntry.self, from: JSONEncoder().encode(entry)) == entry)
    }

    /// The four built-ins are data a person reviews: each starts with Pick on, and each is a
    /// valid Goal loop once the fields it asks for are filled.
    @Test func theBuiltInLoopsAreValidOnceFilledIn() {
        #expect(LoopTemplate.builtIns.map(\.name) == ["Security", "CI health", "Performance", "Bug backlog"])
        for template in LoopTemplate.builtIns {
            var automation = template.automation(cwd: "/r")
            #expect(automation.loop?.pick == .ask, "\(template.name) asks before building")
            if template.asks.contains(.metricCommand) { automation.loop?.metric?.source = .command("scripts/bench.sh") }
            if template.asks.contains(.metricTarget) { automation.loop?.metric?.target = 300 }
            #expect(automation.loopValidationError == nil, "\(template.name): \(automation.loopValidationError ?? "")")
        }
    }

    // MARK: - Older readers

    /// No Goal loop needs a trigger kind an older reader can't decode: the metric trigger and
    /// Continue are flags in the loop section, and the trigger stays manual, schedule or GitHub.
    @Test func aGoalLoopWritesOnlyTriggerKindsOlderReadersKnow() throws {
        let automation = Self.goalLoop()
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(automation)) as? [String: Any])
        #expect(object["trigger"] == nil, "a manual trigger isn't written at all")
        var scheduled = automation
        scheduled.trigger = .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0"))
        let trigger = try #require((JSONSerialization.jsonObject(with: JSONEncoder().encode(scheduled)) as? [String: Any])?["trigger"] as? [String: Any])
        #expect(["manual", "schedule", "github"].contains(trigger["type"] as? String))
    }

    /// The workspace below is what this build writes for a host with one Goal loop (keys sorted).
    /// `aWorkspaceWithAGoalLoopDecodes` reads it with nothing loop-specific, so it runs unchanged
    /// against an older ShepherdCore: that is how an older iPhone reads it.
    static let goalLoopWorkspace = #"""
    {"agents":[],"automations":[{"cwd":"\/r","deleteAfterRun":false,"enabled":true,"id":"goal","loop":{"afterDone":"keepWatching","budget":{"cyclesPerDay":6,"openPRs":2,"stepSeconds":7200,"tokensPerCycle":4000000},"continues":false,"doneCheck":{"type":"metric"},"explore":"top","goal":"p95 under 300 ms","mcpServers":[],"metric":{"better":"lower","intervalSeconds":3600,"slipPercent":5,"source":{"command":"scripts\/bench.sh","type":"command"},"target":300,"unit":"ms"},"onSlip":true,"pick":"ask","placement":{"type":"thisMac"},"signals":[{"github":{"alerts":true,"ciFailures":true,"issues":true,"pullRequests":true},"type":"github"}],"steps":{}},"name":"Checkout latency","prompt":"Make checkout fast"}],"designs":[],"projectExecutions":[],"projects":[],"spaces":[],"tabs":[]}
    """#

    static func goalLoop() -> Automation {
        var automation = Automation(id: AutomationID(rawValue: "goal"), name: "Checkout latency", prompt: "Make checkout fast", cwd: "/r")
        automation.loop = LoopSpec(goal: "p95 under 300 ms",
                                   metric: LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300))
        return automation
    }

    @Test func thisBuildWritesTheGoalLoopWorkspace() throws {
        let state = ShepherdState(automations: [Self.goalLoop()])
        #expect(String(decoding: try Self.sorted.encode(state), as: UTF8.self) == Self.goalLoopWorkspace)
    }

    @Test func aWorkspaceWithAGoalLoopDecodes() throws {
        let state = try JSONDecoder().decode(ShepherdState.self, from: Data(Self.goalLoopWorkspace.utf8))
        #expect(state.automations.map(\.name) == ["Checkout latency"])
        #expect(state.automations.first?.trigger == .manual)
    }
}
