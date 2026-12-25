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

    private func read(_ path: String, _ id: String, start: Double? = nil, end: Double? = nil, description: String? = nil) -> NativeThreadMessage {
        var args: [String: Any] = ["path": path]
        if let description { args["description"] = description }
        return F.tool("read", args: Self.json(args), id: "e-\(id)", callID: id, startedAt: start, timestamp: end)
    }

    private func edit(_ path: String, _ id: String, description: String? = nil, added: Int = 1, removed: Int = 1,
                      start: Double? = nil, end: Double? = nil) -> NativeThreadMessage {
        let old = (0..<removed).map { "old \($0)" }.joined(separator: "\n"), new = (0..<added).map { "new \($0)" }.joined(separator: "\n")
        var args: [String: Any] = ["path": path, "edits": [["oldText": old, "newText": new]]]
        if let description { args["description"] = description }
        return F.tool("edit", args: Self.json(args), id: "e-\(id)", callID: id, startedAt: start, timestamp: end)
    }

    private func described(_ tool: String, _ args: [String: Any], _ description: String, _ id: String, start: Double? = nil, end: Double? = nil,
                           output: String = "") -> NativeThreadMessage {
        F.tool(tool, args: Self.json(args.merging(["description": description]) { $1 }), output: output, id: "e-\(id)", callID: id,
               startedAt: start, timestamp: end)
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
    /// Every platform's open line starts its rows with the boards' verbs, never the tool's name.
    @Test func skillReadsKeepTheProtocolEnvelopeInsideDetails() {
        let args = Self.json(["name": "bundled:taste"])
        let running = NativeActivityCall(F.tool("read_skill", args: args, status: "running"))
        #expect(nativeActivityBurst([running]).label == "Reading skill “taste”")
        #expect(nativeActivityBurst([running]).meta.isEmpty)
        let xml = #"<read-skill-result name="bundled:taste" status="error">unknown-skill</read-skill-result>"#
        let failed = NativeActivityCall(F.tool("read_skill", args: "{}", output: xml, error: true))
        let line = nativeActivityBurst([failed])
        #expect(line.state == .failed && line.label == "Couldn’t read skill")
        #expect(line.meta.contains("taste") && !line.meta.contains("read-skill-result"))
        #expect(failed.output == xml)
        let missing = NativeActivityCall(F.tool("read_skill", args: "{}", output: "unstructured output"))
        #expect(nativeActivityBurst([missing]).label == "Read skill")
        #expect(nativeActivityBurst([missing]).meta.isEmpty)
    }

    @Test func rowsLeadWithTheBoardsVerbs() {
        #expect(NativeActivityCall(bash("ls", "a")).rowVerb == "Ran")
        #expect(NativeActivityCall(read("a.swift", "b")).rowVerb == "Read")
        #expect(NativeActivityCall(edit("a.swift", "c")).rowVerb == "Edited")
    }

    /// A helper's start that has no card reads in words, not as "Spawn".
    @Test(arguments: [("running", false, "Starting a subagent"), ("complete", false, "Started a subagent"),
                      ("complete", true, "Couldn’t start the subagent")])
    func aHelperStartReadsInWords(status: String, error: Bool, verb: String) {
        #expect(NativeActivityCall(F.tool("shepherd_child_start", args: "{}", error: error, status: status)).rowVerb == verb)
    }

    /// A tool with words of its own reads in them when the line is opened, never by its name (Muse Code's to-dos, a goal).
    @Test(arguments: [("write_todos", "complete", false, "Updated the to-do list"), ("write_todos", "running", false, "Updating the to-do list"),
                      ("write_todos", "complete", true, "Couldn’t update the to-do list"), ("read_memory", "complete", false, "Read memory"),
                      ("web_fetch", "complete", false, "Read a page"), ("agent_list", "complete", false, "Listed threads")])
    func aRowWithWordsNeverShowsItsToolName(tool: String, status: String, error: Bool, verb: String) {
        #expect(NativeActivityCall(F.tool(tool, args: "{}", error: error, status: status)).rowVerb == verb)
    }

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

    /// A finished line says the description of the phase's last described call, in the past tense; with none, the rule words.
    @Test func aFinishedLineSaysTheLastDescriptionInThePastTense() {
        let described = [nativeActivityBurst([
            NativeActivityCall(bash("swift test", "a", description: "Running the sidebar tests", start: 0, end: 5_000)),
            NativeActivityCall(bash("swift test", "b", description: "Rerunning the sidebar tests", start: 6_000, end: 9_000)),
            NativeActivityCall(bash("git status", "c", start: 9_500, end: 9_900)),
        ])]
        #expect(described.map(\.label) == ["Reran the sidebar tests"], "the last described call's, in the past tense")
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
        #expect(bursts.map(\.label) == ["Ran the sidebar tests", "Rendering the iPad Overview"], "finished in the past tense, live as the agent said it")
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
        #expect(bursts.map(\.label) == ["Rendered the iPhone Home screen", "Rendering the iPad Overview"])
        #expect(bursts.map(\.state) == [.done, .running])
        #expect(bursts[0].thoughts.map(\.text) == ["The fixture app builds into a shared folder.", "Another agent shares that build folder. Use my own.",
                                                      "No tags on the iPhone. The iPad Overview is the other place."])
        // A different command finished what the first could not: not a retry.
        #expect(bursts[0].meta == "1 failed, then done · 3 thoughts · 2m 33s", "\(bursts[0].meta)")
    }

    @Test func theLiveLineSaysTheRunningCallsDescription() {
        let running = NativeActivityCall(bash("scripts/run-simulator.sh --platform ipad home-fleet", "r", description: "Rendering the iPad Overview",
                                              status: "running", start: 1_000))
        let done = NativeActivityCall(bash("ls", "d", start: 0, end: 500))
        let live = nativeActivityBursts([done, running])[0]
        #expect(live.state == .running && live.label == "Rendering the iPad Overview")
        #expect(live.meta == "scripts/run-simulator.sh --platform ipad home-fleet")
        #expect(nativeActivityBurst([NativeActivityCall(bash("ls", "x", status: "running"))]).label == "Running", "no description: today's words")
    }

    /// An exploring line under the agent's headline says what the rule words would have: the count of files. Reads and searches
    /// are described one by one and still make one phase; the headline is the last description, in the past tense.
    @Test func anExploreHeadlineKeepsTheCountInItsMeta() {
        var messages = [thought("where?", "t0", seconds: 12),
                        described("grep", ["pattern": "hostName", "path": "."], "Finding where rows name their Mac", "g", start: 0, end: 4_000)]
        for index in 0..<5 {
            if index < 3 { messages.append(thought("next \(index)", "t\(index + 1)", seconds: 5)) }
            messages.append(read("f\(index).swift", "r\(index)", start: 10_000 + Double(index) * 9_250, end: 11_000 + Double(index) * 9_250))
        }
        messages.append(F.assistant("Found it."))
        let bursts = lines(nativeTurnPresentation(messages, live: false))
        #expect(bursts.count == 1, "a search and the reads after it are one phase")
        #expect(bursts.map(\.label) == ["Found where rows name their Mac"])
        #expect(bursts[0].meta == "6 files · 4 thoughts · 48s", "\(bursts[0].meta)")

        let eachDescribed = [described("grep", ["pattern": "x"], "Finding the rows", "a"), described("read", ["path": "A.swift"], "Reading the row view", "b"),
                             described("ls", ["path": "."], "Listing the folder", "c")]
        let one = nativeActivityBursts(eachDescribed.map(NativeActivityCall.init))
        #expect(one.map(\.label) == ["Listed the folder"] && one[0].meta == "3 files", "\(one[0].meta)")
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
        #expect(burst.label == "Ran the sidebar tests")
        #expect(burst.meta == "9 passed · 1 retry · 2 thoughts · 1m 28s", "\(burst.meta)")
        #expect(burst.accessibilityLabel == "Ran the sidebar tests, 9 passed, 1 retry, 2 thoughts, 1m 28s, done")
    }

    /// A line that ends on a failure still says what the agent was doing, and what went wrong.
    @Test func aFailedLineKeepsItsFailureAndTakesTheHeadline() {
        var failed = NativeActivityCall(bash("swift test", "a", output: "Command exited with code 65", error: true, start: 0, end: 8_000))
        failed.description = "Running the sidebar tests"
        let burst = nativeActivityBurst([failed], thoughts: [NativeActivityThought(id: "t", text: "x", blocks: [], seconds: nil)])
        #expect(burst.state == .failed && burst.label == "Ran the sidebar tests")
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
        // Only the tools Shepherd's engine extends have one: another tool's `description` argument means something else.
        let other = NativeActivityCall(F.tool("automation_create", args: Self.json(["name": "a", "description": "Nightly bump"]), id: "e", callID: "c"))
        #expect(other.description == nil)
    }

    @Test func aStreamingCallWithPartialArgumentsHasNoDescriptionYet() {
        let call = NativeActivityCall(F.tool("bash", args: #"{"command":"ls","descr"#, status: "streaming", id: "e", callID: "c"))
        #expect(call.description == nil)
        #expect(nativeActivityBurst([call]).label == "Running")
    }

    // MARK: The board

    /// ActivityHeadlines › B, line for line: the words and metas the board draws, from a turn built the way the host serves one.
    @Test func theBoardsTurnDrawsTheBoardsLines() {
        var messages: [NativeThreadMessage] = [
            thought("Rows name the Mac somewhere in the sidebar.", "h-t0", seconds: 3),
            described("grep", ["pattern": "hostName", "path": "App/iOS"], "Finding where rows name their Mac", "g", start: 0, end: 4_000),
        ]
        for index in 0..<5 {
            if index < 2 { messages.append(thought("Check how row \(index) is built.", "h-r\(index)", seconds: 2)) }
            messages.append(read("App/iOS/Home/Row\(index).swift", "r\(index)", start: 10_000 + Double(index) * 9_250, end: 11_000 + Double(index) * 9_250))
        }
        let edits: [(String, Int, Int)] = [("SidebarPaired.swift", 10, 12), ("SidebarPaired.swift", 6, 9), ("ThreadRowLine.swift", 5, 6), ("HomeOverview.swift", 3, 4)]
        for (index, entry) in edits.enumerated() {
            let at = 60_000 + Double(index) * 33_000
            messages.append(thought("Take the host tag out of \(entry.0).", "h-e\(index)", seconds: 4))
            messages.append(edit("App/iOS/Home/\(entry.0)", "ed\(index)", added: entry.1, removed: entry.2, start: at, end: index == 3 ? 160_000 : at + 3_000))
        }
        // A thought stays with the work it follows: the first edit's belongs to the exploring line, these two to the edits.
        messages += [
            thought("Check the diff.", "h-cd", seconds: 2),
            thought("Tests next.", "h-tn", seconds: 3),
            bash("swift test --filter SidebarTests", "t1", description: "Running the sidebar tests", output: "error: 1 test failed\nCommand exited with code 1",
                 error: true, start: 170_000, end: 190_000),
            bash("swift test --filter SidebarTests", "t2", description: "Running the sidebar tests", output: "✔ Test run with 9 tests passed after 3.1 seconds.",
                 start: 192_000, end: 258_000),
            F.assistant("The phone’s sidebar and its Overview both tag rows with their Mac. Rendering the screens to check."),
            thought("The fixture app builds into a shared folder. Start with the iPhone.", "h-p0", seconds: 4),
            bash("scripts/run-simulator.sh --platform iphone home", "p1", description: "Rendering the iPhone Home screen",
                 output: "error: package checkout missing\nCommand exited with code 1", error: true, start: 270_000, end: 280_000),
            thought("Another agent shares that build folder. Use my own.", "h-p1", seconds: 3),
            bash("SHEPHERD_IOS_DERIVED_DATA=/tmp/dd-own scripts/run-simulator.sh home", "p2", description: "Rendering the iPhone Home screen",
                 output: "wrote home-iphone-light.png", start: 285_000, end: 337_000),
            read("home-iphone-light.png", "p3", start: 337_000, end: 338_000),
            thought("No tags on the iPhone. The iPad Overview is the other place that names a Mac.", "h-p2", seconds: 3),
            bash("scripts/run-simulator.sh --platform ipad home-fleet", "live", description: "Rendering the iPad Overview", status: "running", start: 340_000),
        ]
        let presentation = nativeTurnPresentation(messages, live: true)
        let bursts = lines(presentation)
        #expect(bursts.map(\.label) == ["Found where rows name their Mac", "Edited SidebarPaired.swift and 2 more", "Ran the sidebar tests",
                                        "Rendered the iPhone Home screen", "Rendering the iPad Overview"])
        #expect(bursts.map(\.meta) == ["6 files · 4 thoughts · 48s", "+24 \u{2212}31 · 5 thoughts · 1m 40s", "9 passed · 1 retry · 1m 28s",
                                       "1 failed, then done · 3 thoughts · 1m 08s", "scripts/run-simulator.sh --platform ipad home-fleet"])
        #expect(bursts[1].diff == NativeActivityDiff(added: 24, removed: 31) && bursts[1].metaRest == "5 thoughts · 1m 40s")
        #expect(bursts.map(\.state) == [.done, .done, .done, .done, .running])
        // The fourth line holds the failed run, the one that finished it, and the read of its picture.
        #expect(bursts[3].calls.map(\.kind) == [.run, .run, .explore])
        #expect(bursts[3].calls.map(\.stat) == ["failed · package checkout missing", "52s", nil] || bursts[3].calls[2].stat != nil)
        #expect(bursts[3].calls[0].stat == "failed · package checkout missing" && bursts[3].calls[1].stat == "52s")
        #expect(bursts[3].thoughts.count == 3)
    }

    // MARK: A description on every tool

    @Test func everyToolShepherdExtendsCarriesItsDescription() {
        let calls: [(String, [String: Any])] = [("bash", ["command": "ls"]), ("read", ["path": "a"]), ("grep", ["pattern": "x"]), ("find", ["pattern": "*.swift"]),
                                                ("ls", ["path": "."]), ("edit", ["path": "a", "edits": [["oldText": "a", "newText": "b"]]]), ("write", ["path": "a", "content": "x"])]
        for (name, args) in calls {
            let call = NativeActivityCall(described(name, args, "Doing the thing\nand more", "d"))
            #expect(call.description == "Doing the thing", "\(name)")
        }
        let plain = NativeActivityCall(F.tool("read", args: Self.json(["path": "a"]), id: "e", callID: "c"))
        #expect(plain.description == nil)
    }

    @Test func aLineSaysWhatTheAgentSaidForAnyKindOfWork() {
        let reading = nativeActivityBursts([NativeActivityCall(described("read", ["path": "a"], "Reading the row view", "a", start: 0, end: 1_000))])
        #expect(reading.map(\.label) == ["Read the row view"])
        let editing = nativeActivityBursts([NativeActivityCall(edit("a.swift", "b", description: "Removing the host tag", start: 0, end: 1_000))])
        #expect(editing.map(\.label) == ["Removed the host tag"] && editing[0].diff == NativeActivityDiff(added: 1, removed: 1))
        let live = nativeActivityBursts([NativeActivityCall(F.tool("grep", args: Self.json(["pattern": "x", "description": "Finding the rows"]), status: "running", id: "e", callID: "c"))])
        #expect(live.map(\.label) == ["Finding the rows"] && live[0].state == .running)
    }

    // MARK: Phases: a glance among commands

    /// A read of what a command made is a glance: it stays in the phase of its commands, so "Ran, Ran, Read" is one line. Reads
    /// that outnumber the commands are a phase of their own; and a described read or edit never splits its phase.
    @Test func aGlanceAmongCommandsStaysInTheirPhase() {
        func phases(_ calls: [NativeThreadMessage]) -> [[String]] {
            nativeActivityBursts(calls.map(NativeActivityCall.init)).map { $0.calls.map(\.name) }
        }
        let run = { (id: String) in self.bash("render \(id)", id) }, look = { (id: String) in self.read("a\(id).png", id) }
        #expect(phases([run("a"), run("b"), look("c")]) == [["bash", "bash", "read"]])
        #expect(phases([run("a"), look("b"), run("c")]) == [["bash", "read", "bash"]], "a read between commands")
        #expect(phases([run("a"), look("b"), look("c")]) == [["bash", "read"], ["read"]], "a second read outgrows the one command")
        #expect(phases([look("a"), look("b"), run("c")]) == [["read", "read"], ["bash"]], "mostly reads is a phase of reading")
        #expect(phases([run("a"), run("b"), look("c"), look("d"), look("e")]) == [["bash", "bash", "read", "read"], ["read"]])
        // A phase's headline is its commands', never a glance's.
        let burst = nativeActivityBursts([NativeActivityCall(bash("render a", "a", description: "Rendering the screen", start: 0, end: 1_000)),
                                          NativeActivityCall(read("a.png", "b", start: 1_000, end: 1_500, description: "Looking at the picture"))])
        #expect(burst.map(\.label) == ["Rendered the screen"] && burst[0].calls.count == 2 && burst[0].meta == "1.5s", "\(burst[0].meta)")
    }

    @Test func readsAndEditsDescribedOneByOneAreStillOnePhase() {
        let reads = nativeActivityBursts([("A", "Reading the row"), ("B", "Reading the title")].enumerated().map { index, entry in
            NativeActivityCall(read(entry.0, "r\(index)", description: entry.1))
        })
        #expect(reads.map(\.calls.count) == [2])
        let edits = nativeActivityBursts([("A", "Removing the tag"), ("B", "Tidying the spacing")].enumerated().map { index, entry in
            NativeActivityCall(edit(entry.0, "e\(index)", description: entry.1))
        })
        #expect(edits.map(\.calls.count) == [2])
    }

    // MARK: Past tense

    @Test(arguments: [
        ("Running the sidebar tests", "Ran the sidebar tests"), ("Finding where rows name their Mac", "Found where rows name their Mac"),
        ("Building the app", "Built the app"), ("Writing the fixture", "Wrote the fixture"), ("Reading the board", "Read the board"),
        ("Making a copy", "Made a copy"), ("Getting the list", "Got the list"), ("Setting the flag", "Set the flag"),
        ("Seeing what changed", "Saw what changed"), ("Trying again", "Tried again"), ("Doing the rest", "Did the rest"),
        ("Sending the file", "Sent the file"), ("Taking a screenshot", "Took a screenshot"), ("Giving it a name", "Gave it a name"),
        ("Keeping the order", "Kept the order"), ("Putting it back", "Put it back"), ("Telling the host", "Told the host"),
        ("Bringing it in", "Brought it in"), ("Thinking it over", "Thought it over"), ("Leaving the room", "Left the room"),
        ("Splitting the file", "Split the file"), ("Cutting the cable", "Cut the cable"),
    ])
    func irregularVerbsReadInThePastTense(description: String, past: String) {
        #expect(nativePastTense(description) == past)
    }

    @Test(arguments: [
        ("Rendering the iPad Overview", "Rendered the iPad Overview"), ("Creating the card", "Created the card"),
        ("Stopping the server", "Stopped the server"), ("Using my own folder", "Used my own folder"),
        ("Copying the file", "Copied the file"), ("Playing the clip", "Played the clip"), ("Removing the tag", "Removed the tag"),
        ("Rerunning the tests", "Reran the tests"), ("Rebuilding the app", "Rebuilt the app"), ("Overwriting the file", "Overwrote the file"),
        ("rendering the page", "rendered the page"), ("Rendering the iPad OVERVIEW now", "Rendered the iPad OVERVIEW now"),
    ])
    func otherVerbsDropIngAndTakeEd(description: String, past: String) {
        #expect(nativePastTense(description) == past)
    }

    @Test(arguments: ["Sidebar tests", "Ran it", "The rendering of it", "Bring it", "Thing to check", "Sing", "", "Spring cleaning", "123 things", "Ring"])
    func aDescriptionThatDoesNotLeadWithAnIngWordStaysAsWritten(description: String) {
        #expect(nativePastTense(description) == description)
    }

    // MARK: Why a call failed

    @Test(arguments: [
        ("error: package checkout missing\nCommand exited with code 1", "package checkout missing"),
        ("Compiling…\nSources/A.swift:12:5: error: cannot find 'x' in scope\n    x + 1\n    ^\nCommand exited with code 1", "cannot find 'x' in scope"),
        ("fatal: not a git repository (or any of the parent directories): .git\nCommand exited with code 128", "not a git repository (or any of the parent directories)…"),
        ("npm ERR! missing script: build\nCommand exited with code 1", "missing script: build"),
        ("cat: nope: No such file or directory\nCommand exited with code 1", "cat: nope: No such file or directory"),
        ("killed", "killed"),
        ("Starting\nSomething odd happened.\nCommand exited with code 3", "Something odd happened"),
        (String(repeating: "word ", count: 40), String(repeating: "word ", count: 10) + "word…"),
    ])
    func aFailedCommandSaysWhyInItsLastErrorLine(output: String, reason: String) {
        #expect(nativeFailureReason(output) == reason)
    }

    @Test(arguments: ["", "Command exited with code 2", "\n\n", "---\nCommand exited with code 2"])
    func aFailedCommandWithNothingToSayFallsBackToItsExitCode(output: String) {
        #expect(nativeFailureReason(output) == nil)
        let call = NativeActivityCall(bash("make", "a", output: output, error: true))
        let code = nativeExitCode(output)
        #expect(call.stat == code.map { "exit \($0)" } ?? "failed", "\(call.stat ?? "nil")")
    }

    // MARK: Setbacks

    /// The same command again after it failed is a retry; a failure the phase finished past with other work is "N failed, then done".
    @Test func aRetryIsTheSameCommandAgainAndAnythingElseFailedThenDone() {
        func burst(_ commands: [(String, Bool)], description: String? = "Rendering the screen") -> NativeActivityBurst {
            nativeActivityBurst(commands.enumerated().map { index, entry in
                NativeActivityCall(bash(entry.0, "c\(index)", description: description, output: entry.1 ? "error: no\nCommand exited with code 1" : "", error: entry.1,
                                       start: Double(index) * 10_000, end: Double(index) * 10_000 + 9_000))
            })
        }
        #expect(burst([("render a", true), ("render a", false)]).meta == "1 retry · 19s")
        #expect(burst([("render a", true), ("render  a", false)]).meta.contains("1 retry"), "whitespace aside")
        #expect(burst([("render a", true), ("render b", false)]).meta == "1 failed, then done · 19s", "the same description is not the same command")
        #expect(burst([("render a", true), ("render a", true), ("render b", false)]).meta == "1 retry · 1 failed, then done · 29s")
        #expect(burst([("render a", true), ("render b", true), ("render a", false)]).meta.contains("1 retry · 1 failed, then done"))
        #expect(burst([("render a", false)]).meta == "9s")
        // A phase that ends failed is a failed line: it keeps its own failure words.
        let ended = burst([("render a", false), ("render b", true)])
        #expect(ended.state == .failed && ended.meta.contains("failed") && !ended.meta.contains("then done"), "\(ended.meta)")
    }

    /// A command that went on in the background only launched: its line claims no result and no duration, whatever it is.
    @Test func aCommandLaunchedInTheBackgroundClaimsNoResult() {
        let launch = "Command running in background with ID: b1. Output is being written to: /tmp/tasks/b1.output. You will be notified."
        func call(_ command: String, _ output: String, _ id: String, from start: Double) -> NativeActivityCall {
            NativeActivityCall(F.tool("bash", args: #"{"command":"\#(command)","description":"Build the app"}"#, output: output, id: id, callID: id,
                                      startedAt: start, timestamp: start + 2_300))
        }
        let build = call("swift build", launch, "a", from: 0)
        #expect(build.inBackground && build.stat == "in the background")
        #expect(nativeActivityBurst([build]).meta == "in the background")
        let mixed = nativeActivityBurst([build, call("swift build", "Build complete!", "b", from: 3_000)])
        #expect(mixed.meta == "build ok · 1 in the background · 5.3s")
    }
}
