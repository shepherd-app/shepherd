import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// One line per phase of work with a headline over it (ActivityHeadlines › B): thinking folds into the line it sits in, and the
/// agent's own description of a command is the headline.
@Suite("Activity headlines")
struct ActivityHeadlineTests {
    typealias F = Fixture

    private static func json(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
    }

    private func bash(_ command: String, _ id: String, description: String? = nil, output: String = "", error: Bool = false,
                      status: String = "complete", start: Double? = nil, end: Double? = nil) -> NativeThreadMessage {
        var args: [String: Any] = ["command": command]
        if let description { args["description"] = description }
        return F.tool("bash", args: Self.json(args), output: output, error: error, status: status, id: "e-\(id)", callID: id,
                      startedAt: start, timestamp: end)
    }

    private func read(_ path: String, _ id: String, start: Double? = nil, end: Double? = nil) -> NativeThreadMessage {
        F.tool("read", args: Self.json(["path": path]), id: "e-\(id)", callID: id, startedAt: start, timestamp: end)
    }

    private func edit(_ path: String, _ id: String) -> NativeThreadMessage {
        F.tool("edit", args: Self.json(["path": path, "edits": [["oldText": "a", "newText": "b"]]]), id: "e-\(id)", callID: id)
    }

    private func thought(_ text: String, _ id: String, seconds: Double? = nil) -> NativeThreadMessage {
        var message = F.assistant("", thinking: text, id: id)
        message.thinkingSeconds = seconds
        return message
    }

    private func lines(_ presentation: NativeTurnPresentation) -> [NativeActivityBurst] {
        presentation.items.flatMap { item -> [NativeActivityBurst] in
            if case .activity(_, let bursts) = item { bursts } else { [] }
        }
    }

    // MARK: Phases

    /// The reported problem: an agent that writes little prose, thinking and running one command at a time, drew dozens of
    /// "Thought for 2s" and "Ran a command" pairs. It is one line now, with its thoughts counted and kept in order.
    @Test func alternatingThoughtsAndCommandsAreOnePhaseLine() {
        var messages: [NativeThreadMessage] = []
        for index in 0..<5 {
            messages.append(thought("thought \(index)", "t\(index)", seconds: 2))
            messages.append(bash("ls \(index)", "c\(index)", start: Double(index) * 10_000, end: Double(index) * 10_000 + 1_900))
        }
        messages.append(F.assistant("Done."))
        let presentation = nativeTurnPresentation(messages, live: false)
        #expect(presentation.items.count == 2, "one activity line, then the reply")
        let bursts = lines(presentation)
        #expect(bursts.count == 1 && bursts[0].calls.count == 5)
        #expect(bursts[0].thoughts.map(\.text) == (0..<5).map { "thought \($0)" })
        #expect(bursts[0].thoughts.map(\.after) == [0, 1, 2, 3, 4], "each thought leads into the call after it")
        #expect(bursts[0].meta.contains("5 thoughts"), "\(bursts[0].meta)")
        // Opened, the thoughts sit between the calls in the order they happened.
        let order = bursts[0].steps.map { step -> String in
            switch step {
            case .thought(let thought): "t:" + thought.text
            case .call(let call): "c:" + call.detail
            }
        }
        #expect(order == ["t:thought 0", "c:ls 0", "t:thought 1", "c:ls 1", "t:thought 2", "c:ls 2", "t:thought 3", "c:ls 3", "t:thought 4", "c:ls 4"])
    }

    /// A new phase starts when the kind of work changes; consecutive calls of one kind across thoughts are one phase.
    @Test func aNewPhaseStartsWhenTheKindOfWorkChanges() {
        let messages = [
            thought("look", "t0"), read("a.swift", "r0"), thought("more", "t1"), read("b.swift", "r1"),
            thought("change it", "t2"), edit("a.swift", "e0"), thought("check", "t3"), bash("swift test", "b0"), thought("done?", "t4"),
            F.assistant("Finished."),
        ]
        let bursts = lines(nativeTurnPresentation(messages, live: false))
        #expect(bursts.map(\.kind) == [.explore, .edit, .run])
        #expect(bursts.map { $0.thoughts.map(\.text) } == [["look", "more", "change it"], ["check"], ["done?"]],
                "the first leads into the stretch; each other stays with the work it follows, and the last with the work before the reply")
    }

    /// Prose, and the other splits, still end a phase.
    @Test func proseStillEndsAPhase() {
        let messages = [bash("ls", "a"), thought("hm", "t"), F.assistant("Now."), bash("pwd", "b")]
        let presentation = nativeTurnPresentation(messages, live: false)
        #expect(presentation.items.map { item -> String in if case .activity = item { "lines" } else { "other" } } == ["lines", "other", "lines"])
        #expect(lines(presentation).map(\.thoughts.count) == [1, 0])
    }

    /// Thinking with no call beside it keeps its own row.
    @Test func thinkingWithNoCallBesideItStaysARow() {
        let presentation = nativeTurnPresentation([thought("Why?", "t", seconds: 4), F.assistant("Because.")], live: false)
        guard case .thinking(_, let text, _, let seconds, false, _)? = presentation.items.first else { Issue.record("no thinking"); return }
        #expect(text == "Why?" && seconds == 4)
        #expect(lines(presentation).isEmpty)
    }

    /// A call with a card of its own draws no line, so a thought before it waits for the next plain line, or stands as a row.
    @Test func aThoughtNeverLeadsIntoACard() {
        let proposal = F.tool("markup_propose", args: Self.json(["proposals": [["text": "a"]]]), id: "e-p", callID: "p")
        let alone = nativeTurnPresentation([thought("Proposing.", "t"), proposal, F.assistant("Done.")], live: false)
        #expect(alone.items.contains { if case .thinking = $0 { true } else { false } })
        let beside = lines(nativeTurnPresentation([thought("Proposing.", "t"), proposal, bash("ls", "b"), F.assistant("Done.")], live: false))
        #expect(beside.map(\.calls.count) == [1, 1] && beside.map(\.thoughts.count) == [0, 1])
    }

    @Test func theLiveThoughtStaysItsOwnRowAndFinishedOnesFold() {
        var streaming = thought("hmm", "live", seconds: nil)
        streaming.status = "streaming"
        let presentation = nativeTurnPresentation([thought("first", "t"), bash("ls", "a"), streaming], live: true)
        #expect(lines(presentation).map(\.thoughts.count) == [1])
        guard case .thinking(_, "hmm", _, _, true, _)? = presentation.items.last else { Issue.record("no live thinking"); return }
    }

    // MARK: Headlines

    /// A finished line says the description of the phase's last described call, verbatim; with none, the rule words.
    @Test func aFinishedLineSaysTheLastDescriptionVerbatim() {
        let described = [nativeActivityBurst([
            NativeActivityCall(bash("swift test", "a", description: "Running the sidebar tests", start: 0, end: 5_000)),
            NativeActivityCall(bash("swift test", "b", description: "Rerunning the sidebar tests", start: 6_000, end: 9_000)),
            NativeActivityCall(bash("git status", "c", start: 9_500, end: 9_900)),
        ])]
        #expect(described.map(\.label) == ["Rerunning the sidebar tests"], "the last described call's, not rewritten")
        #expect(described[0].meta.hasSuffix("9.9s"))
        let plain = nativeActivityBursts([NativeActivityCall(bash("git status", "d")), NativeActivityCall(bash("git diff", "e"))])
        #expect(plain.map(\.label) == ["Ran 2 commands"])
    }

    /// A command the agent describes in other words than the last one's is the next thing it does: its own line, so the headline of
    /// one never names the work of another; commands with no description stay with the line they follow.
    @Test func aDifferentDescriptionStartsTheNextLine() {
        let tests = NativeActivityCall(bash("swift test", "a", description: "Running the sidebar tests", start: 0, end: 5_000))
        let again = NativeActivityCall(bash("swift test", "b", description: "Running the sidebar tests", start: 6_000, end: 9_000))
        let plain = NativeActivityCall(bash("git status", "c", start: 9_500, end: 9_900))
        let render = NativeActivityCall(bash("scripts/render.sh", "d", description: "Rendering the iPad Overview", status: "running", start: 10_000))
        let bursts = nativeActivityBursts([tests, again, plain, render])
        #expect(bursts.map(\.calls.count) == [3, 1])
        #expect(bursts.map(\.label) == ["Running the sidebar tests", "Rendering the iPad Overview"])
        #expect(bursts.map(\.state) == [.done, .running])
    }

    /// The board's turn: thoughts and described commands with no prose between them fold into the lines they sit in.
    @Test func aTurnWithNoProseDrawsOneLinePerDescribedPhase() {
        let messages = [
            thought("The fixture app builds into a shared folder.", "t0", seconds: 4),
            bash("run-simulator.sh iphone home", "b0", description: "Rendering the iPhone Home screen", output: "error: package checkout missing\nCommand exited with code 1",
                 error: true, start: 1_000, end: 18_000),
            thought("Another agent shares that build folder. Use my own.", "t1", seconds: 3),
            bash("DERIVED=/tmp/dd-own run-simulator.sh home", "b1", description: "Rendering the iPhone Home screen", start: 20_000, end: 154_000),
            thought("No tags on the iPhone. The iPad Overview is the other place.", "t2", seconds: 3),
            bash("run-simulator.sh ipad home-fleet", "b2", description: "Rendering the iPad Overview", status: "running", start: 158_000),
        ]
        let bursts = lines(nativeTurnPresentation(messages, live: true))
        #expect(bursts.map(\.label) == ["Rendering the iPhone Home screen", "Rendering the iPad Overview"])
        #expect(bursts.map(\.state) == [.done, .running])
        #expect(bursts[0].thoughts.map(\.text) == ["The fixture app builds into a shared folder.", "Another agent shares that build folder. Use my own.",
                                                      "No tags on the iPhone. The iPad Overview is the other place."])
        #expect(bursts[0].meta.contains("1 retry · 3 thoughts") && bursts[0].meta.hasSuffix("2m 33s"), "\(bursts[0].meta)")
    }

    @Test func theLiveLineSaysTheRunningCallsDescription() {
        let running = NativeActivityCall(bash("scripts/run-simulator.sh --platform ipad home-fleet", "r", description: "Rendering the iPad Overview",
                                              status: "running", start: 1_000))
        let done = NativeActivityCall(bash("ls", "d", start: 0, end: 500))
        let live = nativeActivityBursts([done, running])[0]
        #expect(live.state == .running && live.label == "Rendering the iPad Overview")
        #expect(live.meta == "scripts/run-simulator.sh --platform ipad home-fleet · step 2")
        #expect(nativeActivityBurst([NativeActivityCall(bash("ls", "x", status: "running"))]).label == "Running", "no description: today's words")
    }

    /// An exploring line under the agent's headline says what the rule words would have: the count of files.
    @Test func anExploreHeadlineKeepsTheCountInItsMeta() {
        var messages = [thought("where?", "t0", seconds: 12), bash("grep -rn name Sources", "g", description: "Finding where rows name their Mac", start: 0, end: 4_000)]
        for index in 0..<5 {
            messages.append(thought("next \(index)", "t\(index + 1)", seconds: 5))
            messages.append(read("f\(index).swift", "r\(index)", start: 10_000 + Double(index) * 1_000, end: 10_900 + Double(index) * 1_000))
        }
        messages.append(F.assistant("Found it."))
        // A command is not exploring: grep through bash is a running phase, so the headline sits on that one.
        let bursts = lines(nativeTurnPresentation(messages, live: false))
        #expect(bursts.map(\.label) == ["Finding where rows name their Mac", "Explored 5 files"])

        let reads = (0..<6).map { NativeActivityCall(read("f\($0).swift", "q\($0)", start: Double($0) * 1_000, end: Double($0) * 1_000 + 900)) }
        var described = reads[5]
        described.description = "Reading the row files"
        let burst = nativeActivityBurst(Array(reads[0..<5]) + [described],
                                        thoughts: (0..<4).map { NativeActivityThought(id: "\($0)", text: "t", blocks: [], seconds: 3, after: $0) })
        #expect(burst.label == "Reading the row files" && burst.meta == "6 files · 4 thoughts · 5.9s", "\(burst.meta)")
    }

    @Test func anEditHeadlineCarriesItsDiffAndNamesTheFirstFile() {
        let burst = nativeActivityBurst([edit("Sources/App/SidebarPaired.swift", "a"), edit("Sources/App/Row.swift", "b"), edit("Sources/App/Home.swift", "c")]
            .map(NativeActivityCall.init),
            thoughts: [NativeActivityThought(id: "t", text: "ok", blocks: [], seconds: nil)])
        #expect(burst.label == "Edited SidebarPaired.swift and 2 more")
        #expect(burst.diff == NativeActivityDiff(added: 3, removed: 3))
        #expect(burst.meta == "+3 \u{2212}3 · 1 thought" && burst.metaRest == "1 thought")
    }

    /// The meta keeps its order: what it did, the setbacks, the thoughts, then the wall time.
    @Test func theMetaEndsWithTheThoughtsThenTheWallTime() {
        let failed = NativeActivityCall(bash("swift test", "a", output: "Command exited with code 1", error: true, start: 0, end: 20_000))
        let passed = NativeActivityCall(bash("swift test", "b", output: "✔ Test run with 9 tests passed after 1 seconds.", start: 20_000, end: 88_000))
        var described = passed
        described.description = "Running the sidebar tests"
        let thoughts = (0..<2).map { NativeActivityThought(id: "\($0)", text: "t", blocks: [], seconds: 2, after: $0) }
        let burst = nativeActivityBurst([failed, described], thoughts: thoughts)
        #expect(burst.label == "Running the sidebar tests")
        #expect(burst.meta == "9 passed · 1 retry · 2 thoughts · 1m 28s", "\(burst.meta)")
        #expect(burst.accessibilityLabel == "Running the sidebar tests, 9 passed, 1 retry, 2 thoughts, 1m 28s, done")
    }

    /// A line that ends on a failure still says what the agent was doing, and what went wrong.
    @Test func aFailedLineKeepsItsFailureAndTakesTheHeadline() {
        var failed = NativeActivityCall(bash("swift test", "a", output: "Command exited with code 65", error: true, start: 0, end: 8_000))
        failed.description = "Running the sidebar tests"
        let burst = nativeActivityBurst([failed], thoughts: [NativeActivityThought(id: "t", text: "x", blocks: [], seconds: nil)])
        #expect(burst.state == .failed && burst.label == "Running the sidebar tests")
        #expect(burst.meta == "swift test · exit 65 · 1 thought · 8s")
    }

    // MARK: Rule words

    @Test(arguments: [
        ("swift test --filter NativeActivityTests", "NativeActivity"),
        ("swift test --filter ShepherdRemoteUnitTests.ActivityTests/aStretch()", "Activity"),
        ("cd x && swift test --filter=\"SidebarPairedTests\" 2>&1 | tail", "SidebarPaired"),
        ("swift test --filter 'X'", "X"),
        ("swift test --filter Tests", "Tests"),
    ])
    func aTestRunNamesItsTargetFromTheFilter(command: String, target: String) {
        #expect(nativeTestTarget(command) == target)
        let burst = nativeActivityBurst([NativeActivityCall(bash(command, "a"))])
        #expect(burst.label == "Ran the \(target) tests")
    }

    @Test(arguments: ["swift test", "swift test --filter 'A|B'", "swift test --filter '^x'", "swift build --filter A"])
    func aTestRunWithNoNameableFilterKeepsTheGenericWords(command: String) {
        let call = NativeActivityCall(bash(command, "a"))
        #expect(call.testTarget == nil)
    }

    @Test func aRunningTestSaysItsTargetToo() {
        let call = NativeActivityCall(bash("swift test --filter SidebarTests", "a", status: "running"))
        #expect(nativeActivityBurst([call]).label == "Running the Sidebar tests")
    }

    // MARK: The description argument

    @Test func theDescriptionIsTheCallsOwnWordsOnOneLine() {
        func described(_ value: Any?) -> String? {
            var args: [String: Any] = ["command": "ls"]
            if let value { args["description"] = value }
            return NativeActivityCall(F.tool("bash", args: Self.json(args), id: "e", callID: "c")).description
        }
        #expect(described("Rendering the iPad Overview") == "Rendering the iPad Overview")
        #expect(described("  Checking the build \nsecond line") == "Checking the build")
        #expect(described("") == nil && described(nil) == nil && described(4) == nil)
        #expect(described(String(repeating: "w", count: 300))?.count == 120)
        // Only bash has one: another tool's `description` argument means something else.
        let other = NativeActivityCall(F.tool("read", args: Self.json(["path": "a", "description": "Reading"]), id: "e", callID: "c"))
        #expect(other.description == nil)
    }

    @Test func aStreamingCallWithPartialArgumentsHasNoDescriptionYet() {
        let call = NativeActivityCall(F.tool("bash", args: #"{"command":"ls","descr"#, status: "streaming", id: "e", callID: "c"))
        #expect(call.description == nil)
        #expect(nativeActivityBurst([call]).label == "Running")
    }
}
