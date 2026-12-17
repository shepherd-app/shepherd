import Testing
import ShepherdProtocol
@testable import ShepherdRemote

@Suite("Thread find")
@MainActor
struct ThreadFindTests {
    private static func message(_ id: String, _ role: String, _ text: String, kind: NativeThreadBlock.Kind = .text) -> NativeThreadMessage {
        NativeThreadMessage(entryID: id, role: role, blocks: [NativeThreadBlock(kind: kind, text: text)])
    }

    private static func row(_ id: String, user: Bool, _ messages: NativeThreadMessage...) -> NativeThreadRow {
        NativeThreadRow(turn: NativeTurn(id: id, isUser: user, messages: messages), presentation: nil, live: false, promptText: nil, startedAt: nil)
    }

    /// A thread, oldest first: four turns that mention otters in what was said, and three that hold the word only where a search
    /// never looks (thinking, a tool call's output).
    private static let rows = [
        row("t0", user: true, message("u0", "user", "Tell me about Otters")),
        row("t1", user: false, message("a1", "assistant", "Sea otters hold hands."), message("a1b", "assistant", "Otters again in the same turn.")),
        row("t2", user: true, message("u2", "user", "And beavers?")),
        row("t3", user: false, message("a3", "assistant", "otter", kind: .thinking), message("r3", "toolResult", "otter.txt")),
        row("t4", user: false, message("r4", "toolResult", "OTTER"), message("a4", "assistant", "Beavers build dams; an OTTER doesn't.")),
        row("t5", user: true, message("u5", "user", "thanks")),
        row("t6", user: true, message("u6", "user", "one more otter")),
    ]

    @Test func matchesAreTheTurnsThatSayItNewestFirstIgnoringCase() {
        let matches = ThreadFind.matches(of: "otter", in: Self.rows)
        #expect(matches.map(\.rowID) == ["t6", "t4", "t1", "t0"], "thinking and tool output never match; one match per turn")
        #expect(matches.map(\.entryID) == ["u6", "a4", "a1", "u0"], "each match names the turn's first message that says it")
        #expect(ThreadFind.matches(of: "", in: Self.rows).isEmpty)
        #expect(ThreadFind.matches(of: "walrus", in: Self.rows).isEmpty)
    }

    @Test func returnWalksBackThroughTheThreadAndWraps() {
        let find = ThreadFind()
        find.query = "otter"
        find.refresh(rows: Self.rows)
        #expect(find.countText == "4 matches")
        #expect(find.step(forward: true)?.rowID == "t6", "↩ from the tail takes the newest")
        #expect(find.countText == "1 of 4")
        #expect(find.step(forward: true)?.rowID == "t4")
        #expect(find.step(forward: true)?.rowID == "t1")
        #expect(find.step(forward: true)?.rowID == "t0")
        #expect(find.step(forward: true)?.rowID == "t6", "past the oldest, ↩ wraps to the newest")
        #expect(find.step(forward: false)?.rowID == "t0", "before the newest, ⇧↩ wraps to the oldest")
        #expect(find.countText == "4 of 4")
        #expect(find.step(forward: false)?.rowID == "t1")
    }

    @Test func shiftReturnFromNoMatchTakesTheOldest() {
        let find = ThreadFind()
        find.query = "otter"
        find.refresh(rows: Self.rows)
        #expect(find.step(forward: false)?.rowID == "t0")
    }

    /// Older pages loading, or a new turn arriving, keep the reader on the turn they were taken to.
    @Test func refreshingKeepsTheReaderOnTheirTurn() {
        let find = ThreadFind()
        find.query = "otter"
        find.refresh(rows: Array(Self.rows.suffix(3)))
        #expect(find.step(forward: true)?.rowID == "t6")
        #expect(find.step(forward: true)?.rowID == "t4")
        find.refresh(rows: Self.rows)
        #expect(find.countText == "2 of 4")
        #expect(find.currentRowID == "t4")
        #expect(find.step(forward: true)?.rowID == "t1", "the next older match is one the older page brought")
        find.query = "beaver"
        find.refresh(rows: Self.rows)
        #expect(find.countText == "2 matches", "a turn that no longer matches leaves the reader on none")
        #expect(find.currentRowID == nil)
    }

    @Test func noMatchesSaySoAndStepNowhere() {
        let find = ThreadFind()
        #expect(find.countText == "")
        find.query = "walrus"
        find.refresh(rows: Self.rows)
        #expect(find.countText == "No matches")
        #expect(find.step(forward: true) == nil)
    }

    @Test func openingAgainAsksForTheFieldAgainAndClosingKeepsTheQuery() {
        let find = ThreadFind()
        find.open()
        find.open()
        #expect(find.isOpen && find.openRequests == 2)
        find.query = "otter"
        find.refresh(rows: Self.rows)
        find.step(forward: true)
        find.close()
        #expect(!find.isOpen && find.query == "otter" && find.current == nil)
        #expect(find.currentRowID == nil)
    }
}
