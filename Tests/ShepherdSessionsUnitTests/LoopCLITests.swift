import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// `shepherd-cli loop` (`LoopCommand`): what it reads of the host and prints. `context` prints what an agent's `loop_read` gets (the
/// host's own text, `LoopContext`), `--json` the same with what a script reads without parsing it, and `signal` drops a file in a
/// goal loop's inbox. The host here is a stand-in; `LoopCycleServerTests` runs the command against a real one.
@Suite("Loop CLI")
struct LoopCLITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let goal = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: "/tmp/acme",
                                 trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                 loop: LoopSpec(goal: "p95 of checkout under 300 ms",
                                                metric: LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300)))
    static let run = Automation(name: "Nightly triage", prompt: "Triage what came in.", cwd: "/tmp/acme", enabled: false)
    static let cycle = LoopCycle(number: 3, revision: 5, trigger: "Scheduled run", startedAt: now.timeIntervalSince1970 - 600, phase: .picking,
                                 steps: [LoopStepRecord(step: .suggest, agentID: AgentID(rawValue: "s"), state: .done, startedAt: 0, endedAt: 60),
                                         LoopStepRecord(step: .solutions, agentID: AgentID(rawValue: "o"), state: .done, startedAt: 60, endedAt: 300,
                                                        host: "Mac mini")],
                                 suggestions: [LoopSuggestion(id: "s1", title: "Cache tax rates per region", state: .solved)],
                                 options: [LoopOption(id: "s1-a", suggestionID: "s1", letter: "A", title: "In-memory cache", recommended: true),
                                           LoopOption(id: "s1-b", suggestionID: "s1", letter: "B", title: "Precompute at deploy")])
    static let readings = [LoopReading(at: now.timeIntervalSince1970 - 86_400, value: 410), LoopReading(at: now.timeIntervalSince1970 - 60, value: 380)]
    /// Newest first, as the host pages them.
    static let journal = [LoopJournalEntry(at: now.timeIntervalSince1970 - 100, kind: .note, cycle: 3, text: "Don't touch the payment SDK"),
                          LoopJournalEntry(at: now.timeIntervalSince1970 - 9_000, kind: .lesson, cycle: 2, text: "Caching the cart helped")]

    /// A host with the two loops; `sent` collects every request it was asked.
    static func host(_ sent: Sent = Sent()) -> LoopCommand.Host {
        LoopCommand.Host(automations: { [goal, run] }, request: { id, request in
            sent.add(id, request)
            switch request {
            case .cycles: return .cycles([cycle])
            case .readings: return .readings(readings)
            case .journal: return .journal(LoopJournalPage(entries: journal))
            default: return .ok
            }
        })
    }

    final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(AutomationID, RemoteAutomationRequest)] = []
        func add(_ id: AutomationID, _ request: RemoteAutomationRequest) { lock.withLock { stored.append((id, request)) } }
        var all: [(AutomationID, RemoteAutomationRequest)] { lock.withLock { stored } }
    }

    @Test func contextAsJSONMatchesLoopRead() async throws {
        let loopRead = LoopContext.text(Self.goal, cycles: [Self.cycle], readings: Self.readings, journal: Self.journal.reversed(), now: Self.now)
        let text = try await LoopCommand.run(.context(loop: "checkout LATENCY", json: false), host: Self.host(), now: Self.now)
        #expect(text == loopRead, "by name, any case, the text is loop_read's")
        #expect(text.contains("Solutions: done on Mac mini") && text.contains("Waiting for a pick"))

        let json = try await LoopCommand.run(.context(loop: Self.goal.id.rawValue, json: true), host: Self.host(), now: Self.now)
        let decoded = try JSONDecoder().decode(LoopCommand.LoopJSON.self, from: Data(json.utf8))
        #expect(decoded.context == loopRead)
        #expect(decoded.id == Self.goal.id.rawValue && decoded.shape == "goal" && decoded.goal == "p95 of checkout under 300 ms")
        #expect(decoded.cycle == Self.cycle)
    }

    @Test func listPrintsLoopListsLinesAndARunLoopsContextIsItsPrompt() async throws {
        let list = try await LoopCommand.run(.list(json: false), host: Self.host(), now: Self.now)
        #expect(list == LoopContext.list([Self.goal, Self.run]) { $0 == Self.goal.id ? Self.cycle : nil })
        #expect(list.contains("[goal]") && list.contains("· cycle 3 picking") && list.contains("Nightly triage  [run, off]"))
        let rows = try JSONDecoder().decode([LoopCommand.LoopJSON].self,
                                            from: Data(try await LoopCommand.run(.list(json: true), host: Self.host()).utf8))
        #expect(rows.map(\.shape) == ["goal", "run"] && rows.allSatisfy { $0.context == nil })

        let sent = Sent()
        let context = try await LoopCommand.run(.context(loop: "Nightly triage", json: false), host: Self.host(sent))
        #expect(context.contains("is a run loop") && context.contains("Triage what came in."))
        #expect(sent.all.isEmpty, "a run loop has no cycles to read")
    }

    @Test func signalDropsTheFileInAGoalLoopsInboxOnly() async throws {
        let sent = Sent()
        let said = try await LoopCommand.run(.signal(loop: "Checkout latency", name: "crash.log", text: "p95 spiked"), host: Self.host(sent))
        #expect(said.contains("crash.log") && said.contains("Checkout latency"))
        #expect(sent.all.count == 1 && sent.all.first?.0 == Self.goal.id && sent.all.first?.1 == .addSignal(name: "crash.log", text: "p95 spiked"))
        await #expect(throws: LoopCommand.Failure.self, "a run loop has no inbox") {
            _ = try await LoopCommand.run(.signal(loop: "Nightly triage", name: "x", text: "y"), host: Self.host())
        }
        await #expect(throws: LoopCommand.Failure.self, "an unknown loop is named back") {
            _ = try await LoopCommand.run(.context(loop: "Security", json: false), host: Self.host())
        }
    }

    @Test func argumentsParseAndAnythingElseIsTheUsage() throws {
        let none: (String) throws -> Data = { _ in Issue.record("nothing to read"); return Data() }
        #expect(try LoopCommand.parse(["list"], read: none) == .list(json: false))
        #expect(try LoopCommand.parse(["context", "Checkout latency", "--json"], read: none) == .context(loop: "Checkout latency", json: true))
        #expect(try LoopCommand.parse(["signal", "Checkout latency", "-"]) { _ in Data("from stdin".utf8) }
                == .signal(loop: "Checkout latency", name: "stdin", text: "from stdin"))
        #expect(try LoopCommand.parse(["signal", "x", "/tmp/logs/crash.log"]) { _ in Data("boom".utf8) } == .signal(loop: "x", name: "crash.log", text: "boom"))
        for words in [["list", "extra"], ["context"], ["signal", "x"], ["pick", "x"], []] {
            #expect(throws: LoopCommand.Failure.self, "\(words)") { _ = try LoopCommand.parse(words, read: none) }
        }
        #expect(throws: LoopCommand.Failure.self, "a signal over the inbox's size") {
            _ = try LoopCommand.parse(["signal", "x", "big"]) { _ in Data(count: LoopCommand.signalLimit + 1) }
        }
        #expect(LoopCommand.argument == "--loop", "shepherd-cli runs the app with this (LoopCLI.appArgument)")
    }
}
