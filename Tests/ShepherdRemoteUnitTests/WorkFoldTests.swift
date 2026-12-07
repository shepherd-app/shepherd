import Foundation
import ShepherdProtocol
@testable import ShepherdRemote
import Testing

/// A finished turn's work folds under "Worked for" above its reply (WorkedFor boards); a live turn, a reply with no tool work,
/// and a turn that ended without a reply show everything.
@Suite("Worked for fold")
struct WorkFoldTests {
    typealias F = Fixture

    /// What a closed fold leaves on screen, as each item's kind.
    private static func shown(_ presentation: NativeTurnPresentation, live: Bool = false) -> [String] {
        let hidden = presentation.workFold(live: live)?.hidden ?? []
        return presentation.items.filter { !hidden.contains($0.id) }.map { String($0.id.prefix { $0 != ":" }) }
    }

    @Test func aFinishedTurnFoldsEverythingBeforeItsReply() {
        let messages = [
            F.assistant("Looking first.", thinking: "Where are the labels?"), F.tool("read", args: #"{"path":"a.swift"}"#),
            F.assistant("Editing now."), F.tool("edit", args: #"{"path":"a.swift"}"#),
            F.assistant("Removed the labels."), F.assistant("The tests pass."),
        ]
        let presentation = nativeTurnPresentation(messages, live: false)
        #expect(presentation.workFold(live: false) != nil)
        #expect(Self.shown(presentation) == ["prose", "prose"], "both parts of the reply stay; the work before it folds")
    }

    @Test func aLiveTurnShowsItsWork() {
        let messages = [F.tool("read"), F.assistant("Writing the reply.", status: "streaming")]
        let presentation = nativeTurnPresentation(messages, live: true)
        #expect(presentation.workFold(live: true) == nil, "it folds once the reply has landed and the turn is over")
    }

    @Test(arguments: [
        ("a reply alone", [F.assistant("Hi.")]),
        ("thinking and a reply", [F.assistant("Hi.", thinking: "Greet them.")]),
        ("ends in a call", [F.assistant("Running it."), F.tool("bash")]),
        ("stopped", [F.tool("bash"), F.assistant("Half a reply", status: "aborted")]),
    ])
    func turnsWithNoWorkOrNoReplyDoNotFold(_ name: String, _ messages: [NativeThreadMessage]) {
        #expect(nativeTurnPresentation(messages, live: false).workFold(live: false) == nil, Comment(rawValue: name))
    }

    @Test func aSteerStaysInSightUnderAClosedFold() {
        let messages = [F.tool("read"), F.user("Use the other file."), F.tool("edit"), F.assistant("Done.")]
        let presentation = nativeTurnPresentation(messages, live: false)
        #expect(Self.shown(presentation) == ["steer", "prose"])
    }

    /// Subagents that finished after the reply put their record at the end of the turn: the reply is still the reply, and the work
    /// before it still folds.
    @Test func aRecordAfterTheReplyStillLetsTheWorkFold() {
        let record = NativeSubagentRecord(started: NativeSubagentRecordLine(title: "Started 1 subagent", meta: "a"),
                                          finished: NativeSubagentRecordLine(title: "1 subagent finished", meta: "4m"), finishedAt: 50)
        var spawn = F.tool("shepherd_child_start", callID: "s1")
        spawn.timestamp = 2
        var read = F.tool("read")
        read.timestamp = 3
        var reply = F.assistant("All done.")
        reply.timestamp = 10
        let presentation = nativeTurnPresentation([spawn, read, reply], live: false, cards: NativeCardLayout(callIDs: ["s1"], record: record))
        #expect(presentation.workFold(live: false) != nil)
        #expect(Self.shown(presentation) == ["subagents", "prose", "subagents"])
    }

    /// A board the agent showed is drawn as its card, which a closed fold keeps; an ordinary line is not.
    @Test func aBoardLineIsOneAClosedFoldKeeps() {
        var shown = F.tool("design_show")
        shown.designBoard = UUID()
        let presentation = nativeTurnPresentation([shown, F.tool("read"), F.assistant("Here it is.")], live: false)
        let bursts = presentation.items.compactMap { if case .activity(_, let bursts) = $0 { bursts } else { nil } }.flatMap { $0 }
        #expect(bursts.map(\.showsBoard) == [true, false])
    }

    @Test func theLineSaysHowLongTheTurnTook() {
        #expect(nativeWorkedForText(startedAt: 1_000, endedAt: 382_000) == "Worked for 6m 21s")
        #expect(nativeWorkedForText(startedAt: 1_000, endedAt: 49_000) == "Worked for 48s")
        #expect(nativeWorkedForSpokenText(startedAt: 1_000, endedAt: 382_000) == "Worked for 6 minutes 21 seconds")
        #expect(nativeWorkedForText(startedAt: nil, endedAt: 382_000) == "Worked", "untimed history still opens")
        #expect(nativeWorkedForText(startedAt: 1_000, endedAt: 1_500) == "Worked")
    }

    /// The row height estimate stays low: a closed fold draws one line where its work was.
    @Test func theHeightEstimateCountsTheFoldedLine() {
        let messages = [F.tool("read"), F.assistant(String(repeating: "Interim words. ", count: 40)), F.tool("edit"), F.assistant("Done.")]
        let presentation = nativeTurnPresentation(messages, live: false)
        let folded = NativeRowHeight.presentation(presentation, live: false)
        let open = NativeRowHeight.presentation(presentation, live: true)
        #expect(folded < open)
        #expect(folded == NativeRowHeight.line + NativeRowHeight.item(presentation.items.last!))
    }
}
