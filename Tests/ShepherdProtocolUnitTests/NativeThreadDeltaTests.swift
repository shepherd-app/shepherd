import Foundation
import ShepherdCore
@testable import ShepherdProtocol
import Testing

/// `NativeThreadDelta`: the page a client rebuilds is the page the host holds, whatever happened to the thread in between.
@Suite("Thread deltas")
struct NativeThreadDeltaTests {
    static func text(_ text: String) -> NativeThreadBlock { NativeThreadBlock(kind: .text, text: text) }

    static func row(_ id: String, _ blocks: [NativeThreadBlock], role: String = "assistant", status: String? = nil) -> NativeThreadMessage {
        NativeThreadMessage(entryID: id, role: role, blocks: blocks, status: status)
    }

    static func page(_ messages: [NativeThreadMessage] = [], _ provisional: [NativeThreadMessage] = [], revision: UInt64 = 1,
                     generation: String = "g") -> NativeThreadSnapshot {
        NativeThreadSnapshot(piSessionID: "s", generation: generation, revision: revision, running: true, model: "anthropic/claude-opus-4-5",
                             supportedActions: ["send", "abort"], dialogsSupported: true, dialogs: [], messages: messages,
                             provisional: provisional, clipped: false, runtime: "rpc")
    }

    /// History, a changed live row, a new one and a field left out: every kind of run, for the wire goldens.
    static let sample: NativeThreadDelta = {
        let history = [row("1", [text(String(repeating: "a", count: 500))], role: "user"), row("2", [text(String(repeating: "b", count: 500))])]
        let held = page(history, [row("live:1", [text("Reading")], status: "streaming")])
        let next = page(history, [row("live:1", [text("Reading the file")], status: "streaming"), row("live:2", [text("ok")], role: "toolResult")], revision: 2)
        return NativeThreadDelta(from: held, to: next)!
    }()

    /// What `held` becomes once the change to `next` has crossed the wire. nil when the host sends the whole page.
    static func crossed(_ held: NativeThreadSnapshot, _ next: NativeThreadSnapshot) throws -> (page: NativeThreadSnapshot, bytes: Int)? {
        guard let delta = NativeThreadDelta(from: held, to: next) else { return nil }
        let line = try NDJSON.encode(RemoteReply.nativeThreadDelta(id: 7, delta: delta))
        guard case .nativeThreadDelta(7, let received) = try NDJSON.decode(RemoteReply.self, from: line.dropLast()) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return (try #require(received.applied(to: held)), line.count)
    }

    // MARK: - Every change, at random

    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Pieces a stream splits text into: halves of one character among them.
    static let pieces = ["word ", "e", "\u{301}", "\r", "\n", "👩", "\u{200D}", "💻", "🇫", "🇷", "中文", "\"\\/", "\u{FEFF}", "\t`code`",
                         String(repeating: "A long paragraph. ", count: 40)]

    /// One thing that happens to a thread.
    static func change(_ page: inout NativeThreadSnapshot, _ next: inout Int, using random: inout SplitMix64) {
        func id() -> String { next += 1; return "row-\(next)" }
        func prose() -> String { (0..<Int.random(in: 1...6, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined() }
        switch Int.random(in: 0..<22, using: &random) {
        case 0...5: // The reply grows.
            guard let row = page.provisional.indices.last, let block = page.provisional[row].blocks.indices.randomElement(using: &random) else { fallthrough }
            page.provisional[row].blocks[block].text += prose()
        case 6: // A live row starts.
            page.provisional.append(row(id(), [text(prose())], status: "streaming"))
        case 7: // Thinking, then text in one row.
            page.provisional.append(row(id(), [NativeThreadBlock(kind: .thinking, text: prose()), text("")]))
        case 8: // A tool row's status and output change.
            guard let index = page.provisional.indices.randomElement(using: &random) else { return }
            page.provisional[index].status = ["running", "complete", nil].randomElement(using: &random)!
            page.provisional[index].argumentsText = prose()
            page.provisional[index].timestamp = Double(next) + 0.25
        case 9: // The turn folds into history under its saved ids.
            page.messages += page.provisional.map { var row = $0; row.entryID = id(); return row }
            page.provisional = []
        case 10: // It folds with the same rows.
            page.messages += page.provisional
            page.provisional = []
        case 11: // The page slides on.
            guard page.messages.count > 3 else { return }
            page.messages.removeFirst(Int.random(in: 1...3, using: &random))
            page.olderCursor = page.messages.first?.entryID
        case 12: // An older row is edited.
            guard let index = page.messages.indices.randomElement(using: &random) else { return }
            page.messages[index].blocks = [text(prose())]
        case 13: // One is removed.
            guard let index = page.messages.indices.randomElement(using: &random) else { return }
            page.messages.remove(at: index)
        case 14:
            page.messages.shuffle(using: &random)
        case 15: // Two rows share an id.
            guard let row = page.messages.randomElement(using: &random) else { return }
            page.messages.insert(Self.row(row.entryID, [text(prose())]), at: Int.random(in: 0...page.messages.count, using: &random))
        case 16: // Compaction.
            page.messages = [Self.row(id(), [text(prose())], role: "compactionSummary")] + page.messages.suffix(2)
            page.olderCursor = nil
        case 17: // Stop.
            page.running.toggle()
            for index in page.provisional.indices { page.provisional[index].status = "aborted" }
        case 18: // A question opens or closes.
            page.dialogs = page.dialogs.isEmpty ? [NativeThreadDialog(id: id(), kind: .select, title: prose(), options: ["Yes", "No"])] : []
        case 19:
            page.queue = [nil, NativeQueue(), NativeQueue(items: [NativeQueuedMessage(id: UUID(), text: prose(), sentAt: 1)], paused: true)].randomElement(using: &random)!
        case 20:
            page.commands = [nil, [], [NativeCommand(name: "plan", description: prose())]].randomElement(using: &random)!
            page.stats = NativeThreadStats(contextTokens: next)
            page.supportedActions = [["send"], ["send", "abort"], []].randomElement(using: &random)!
        default:
            page.subagents = [nil, [], [ChildRun(runID: "r", label: prose(), state: "running")]].randomElement(using: &random)!
            page.goal = [nil, NativeGoal(id: "goal", text: prose(), state: .checking)].randomElement(using: &random)!
        }
    }

    /// The client's page is built only from what it was sent, one answer on another, as in a thread left open.
    @Test(arguments: 1...40)
    func aClientHoldsTheHostsPageWhateverHappensToTheThread(seed: UInt64) throws {
        var random = SplitMix64(state: seed)
        var next = 0
        var host = Self.page((1...Int.random(in: 1...30, using: &random)).map { Self.row("history-\($0)", [Self.text("Message \($0) says something.")]) })
        var client = host
        var deltas = 0
        for _ in 0..<60 {
            let held = host
            for _ in 0..<Int.random(in: 0...4, using: &random) { Self.change(&host, &next, using: &random) }
            host.revision += 1
            if let delta = NativeThreadDelta(from: held, to: host) {
                deltas += 1
                let line = try NDJSON.encode(RemoteReply.nativeThreadDelta(id: 1, delta: delta))
                guard case .nativeThreadDelta(_, let received) = try NDJSON.decode(RemoteReply.self, from: line.dropLast()) else {
                    Issue.record("not a delta"); return
                }
                client = try #require(received.applied(to: client))
            } else {
                client = host
            }
            try #require(client == host)
            // Equal text can have other bytes (a composed é); these are the same ones.
            try #require(try NDJSON.encode(client) == NDJSON.encode(host))
        }
        #expect(deltas > 15, "\(deltas) of 60 answers were deltas")
    }

    // MARK: - Named cases

    /// Cut wherever a chunk ends, inside a character too.
    @Test(arguments: [("e", "\u{301} accent"), ("👩", "\u{200D}💻"), ("line\r", "\nnext"), ("🇫", "🇷"), ("👍", "🏽"), ("한", "국"), ("a", "\u{FEFF}b"), ("say \"", "\\\"")])
    func appendedTextIsJoinedByteForByte(before: String, added: String) throws {
        let history = [Self.row("1", [Self.text(String(repeating: "h", count: 4096))])]
        let held = Self.page(history, [Self.row("live", [Self.text(before)])])
        let next = Self.page(history, [Self.row("live", [Self.text(before + added)])], revision: 2)
        let delta = try #require(NativeThreadDelta(from: held, to: next))
        guard case .grown(1, let row, [0])? = delta.provisional.first else { Issue.record("sent \(delta.provisional)"); return }
        #expect(Array(row.blocks[0].text.utf8) == Array(added.utf8))
        let rebuilt = try #require(try Self.crossed(held, next)).page
        #expect(Array(rebuilt.provisional[0].blocks[0].text.utf8) == Array((before + added).utf8))
    }

    /// Swift calls "é" and "e\u{301}" equal. A row that only changed so is kept, and text that follows either still joins on.
    @Test func canonicallyEqualTextNeverMovesTheCut() throws {
        let history = [Self.row("1", [Self.text(String(repeating: "h", count: 4096))])]
        let composed = Self.page(history, [Self.row("live", [Self.text("caf\u{E9}")])])
        let decomposed = Self.page(history, [Self.row("live", [Self.text("cafe\u{301}")])], revision: 2)
        let grown = Self.page(history, [Self.row("live", [Self.text("cafe\u{301} au lait")])], revision: 3)
        var client = try #require(try Self.crossed(composed, decomposed)).page
        #expect(client == decomposed)
        client = try #require(NativeThreadDelta(from: decomposed, to: grown)?.applied(to: client))
        #expect(client == grown)
    }

    /// The count this is for: what a poll costs while a reply streams, at any length of the reply and of the page.
    @Test(arguments: [2_000, 20_000, 200_000])
    func aGrowingReplyCostsWhatWasAdded(length: Int) throws {
        let history = (1...50).map { Self.row("history-\($0)", [Self.text(String(repeating: "Tool output. ", count: 100))], role: "toolResult") }
        var held = Self.page(history, [Self.row("live", [Self.text(String(repeating: "r", count: length))], status: "streaming")])
        held.commands = (1...100).map { NativeCommand(name: "command-\($0)", description: "Does one thing") }
        var next = held
        next.revision += 1
        next.provisional[0].blocks[0].text += String(repeating: "s", count: 100)
        let (page, bytes) = try #require(try Self.crossed(held, next))
        #expect(page == next)
        #expect(bytes < 1_000, "\(bytes) B for 100 B of text")
        #expect(try NDJSON.encode(next).count > 60_000 + length)
    }

    /// Every field, set, changed and cleared: one that `fields` doesn't name travels as it is.
    @Test func eachFieldFollowsTheHostWhenItChangesAndWhenItGoes() throws {
        typealias Edit = (inout NativeThreadSnapshot) -> Void
        let sets: [(String, Edit, Edit)] = [
            ("running", { $0.running = false }, { $0.running = true }),
            ("model", { $0.model = "a/b" }, { $0.model = nil }),
            ("thinking", { $0.thinking = "high" }, { $0.thinking = nil }),
            ("thinkingLevels", { $0.thinkingLevels = ["off", "high"] }, { $0.thinkingLevels = nil }),
            ("supportedActions", { $0.supportedActions = ["send"] }, { $0.supportedActions = [] }),
            ("dialogs", { $0.dialogs = [NativeThreadDialog(id: "q", kind: .confirm, title: "Go?")] }, { $0.dialogs = [] }),
            ("widgets", { $0.widgets = [NativeThreadWidget(namespace: "n", key: "k", kind: .text, text: "t")] }, { $0.widgets = nil }),
            ("no widgets", { $0.widgets = [] }, { $0.widgets = nil }),
            ("olderCursor", { $0.olderCursor = "1" }, { $0.olderCursor = nil }),
            ("clips", { $0.clips = NativeThreadClips(live: 2); $0.clipped = true }, { $0.clips = nil; $0.clipped = false }),
            ("stats", { $0.stats = NativeThreadStats(contextTokens: 1) }, { $0.stats = nil }),
            ("commands", { $0.commands = [NativeCommand(name: "c")] }, { $0.commands = nil }),
            ("subagents", { $0.subagents = [ChildRun(runID: "r", label: "l", state: "running")] }, { $0.subagents = nil }),
            ("queue", { $0.queue = NativeQueue(paused: true) }, { $0.queue = nil }),
            ("context", { $0.context = NativeThreadContext(tokens: 1) }, { $0.context = nil }),
            ("retry", { $0.retry = NativeThreadRetry(attempt: 1, maxAttempts: 3, retryAt: 9) }, { $0.retry = nil }),
            ("checkpointRecovery", { $0.checkpointRecovery = NativeCheckpointRecovery(refusal: "recovery_busy") }, { $0.checkpointRecovery = nil }),
            ("serviceTiers", { $0.serviceTier = "fast"; $0.serviceTiers = ["standard", "fast"] }, { $0.serviceTier = nil; $0.serviceTiers = nil }),
            ("goal", { $0.goal = NativeGoal(id: "g", text: "Tests pass", state: .checking) }, { $0.goal = nil }),
            ("liveRequest", { $0.liveRequest = NativeResponseTiming(sentAt: 1) }, { $0.liveRequest = nil }),
            ("hookStatus", { $0.hookStatus = "h" }, { $0.hookStatus = nil }),
            ("backgroundWork", { $0.backgroundWork = "b"; $0.backgroundSince = 2 }, { $0.backgroundWork = nil; $0.backgroundSince = nil }),
            ("suggestedPrompt", { $0.suggestedPrompt = "s" }, { $0.suggestedPrompt = nil }),
            ("turnChanges", { $0.turnChanges = [ChangesTurn(startedAt: 1, state: .ready)] }, { $0.turnChanges = nil }),
            ("backgroundTasks", { $0.backgroundTasks = [NativeBackgroundTask(id: "t", title: "Tests", startedAt: 1)] }, { $0.backgroundTasks = nil }),
            ("startProblem", { $0.startProblem = NativeStartProblem(kind: .notSignedIn) }, { $0.startProblem = nil }),
            ("runtime", { $0.runtime = "another" }, { $0.runtime = nil }),
            ("parkedForUpdate", { $0.parkedForUpdate = true }, { $0.parkedForUpdate = nil }),
            ("movesTo", { $0.movesTo = "m" }, { $0.movesTo = nil }),
            ("originsProblem", { $0.originsProblem = "o" }, { $0.originsProblem = nil }),
            ("initializing", { $0.initializing = true }, { $0.initializing = nil }),
            ("preview", { $0.preview = true }, { $0.preview = nil }),
            ("dialogsSupported", { $0.dialogsSupported.toggle() }, { $0.dialogsSupported.toggle() }),
        ]
        var full = Self.page([Self.row("1", [Self.text("hello")])])
        for (_, set, _) in sets { set(&full) }
        let bare = Self.page([Self.row("1", [Self.text("hello")])])
        // A property this list forgets: the rows and what names the page are tested apart.
        let apart: Set = ["piSessionID", "generation", "revision", "messages", "provisional"]
        for (plain, set) in zip(Mirror(reflecting: bare).children, Mirror(reflecting: full).children) where !apart.contains(plain.label ?? "") {
            #expect(String(describing: plain.value) != String(describing: set.value), "add \(plain.label ?? "") to this test")
        }
        for (name, set, clear) in sets {
            for (held, edit) in [(full, clear), (bare, set)] {
                var next = held
                edit(&next)
                next.revision += 1
                #expect(try Self.crossed(held, next)?.page == next, "\(name)")
            }
        }
        #expect(try Self.crossed(full, full)?.page == full)
    }

    @Test func aWholePageIsSentWhenMostOfItWouldTravelAnyway() {
        let held = Self.page((1...20).map { Self.row("a\($0)", [Self.text(String(repeating: "a", count: 1000))]) })
        let compacted = Self.page((1...20).map { Self.row("b\($0)", [Self.text(String(repeating: "b", count: 1000))]) }, revision: 2)
        #expect(NativeThreadDelta(from: held, to: compacted) == nil)
        var other = held
        other.generation = "another"
        #expect(NativeThreadDelta(from: held, to: other) == nil)
        other = held
        other.piSessionID = "another"
        #expect(NativeThreadDelta(from: held, to: other) == nil)
    }

    /// A delta for another page is refused whole: nothing half applied is ever returned.
    @Test func aDeltaThatDoesNotFitIsRefused() throws {
        let held = Self.page([Self.row("1", [Self.text("one")]), Self.row("2", [Self.text("two")])])
        func refuses(_ edit: (inout NativeThreadDelta) -> Void) throws {
            var delta = try #require(NativeThreadDelta(from: held, to: held))
            edit(&delta)
            #expect(delta.applied(to: held) == nil)
        }
        try refuses { $0.same.append("aFieldFromANewerHost") }
        try refuses { $0.messages = [.kept(from: 1, count: 2)] }
        try refuses { $0.messages = [.kept(from: 0, count: -1)] }
        try refuses { $0.messages = [.kept(from: -1, count: 1)] }
        try refuses { $0.messages = [.kept(from: 2, count: .max)] }
        try refuses { $0.provisional = [.grown(from: 9, row: Self.row("1", [Self.text("x")]), appends: [0])] }
        try refuses { $0.provisional = [.grown(from: 0, row: Self.row("1", [Self.text("x")]), appends: [1])] }
        try refuses { $0.shell.generation = "another" }
        try refuses { $0.shell.piSessionID = "another" }
    }

    // MARK: - The pages kept

    @Test func aConnectionKeepsTheLastPageOfItsNewestThreads() throws {
        var pages = NativeThreadPages()
        let ids = (0...NativeThreadPages.limit).map { AgentID(rawValue: "agent-\($0)") }
        for (index, id) in ids.enumerated() { pages.keep(Self.page(revision: UInt64(index)), of: id, answering: index) }
        #expect(pages.pages.count == NativeThreadPages.limit)
        #expect(pages[ids[0]] == nil, "the one pulled longest ago makes room")

        // Answered out of order: the later request's page stays.
        pages.keep(Self.page(revision: 50), of: ids[1], answering: 50)
        pages.keep(Self.page(revision: 49), of: ids[1], answering: 49)
        #expect(pages[ids[1]]?.id == 50 && pages[ids[1]]?.snapshot.revision == 50)
        pages.release { $0 != ids[1] }
        #expect(pages.pages.map(\.agentID) == [ids[1]])
        pages.release(ids[1])
        #expect(pages.pages.isEmpty)
    }
}
