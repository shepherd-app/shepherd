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
