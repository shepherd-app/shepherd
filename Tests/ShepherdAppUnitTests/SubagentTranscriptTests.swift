import Foundation
import ShepherdProtocol
import ShepherdRemote
import Testing
@testable import ShepherdApp

/// The inspector's transcript pages: a reload keeps what the reader already paged in.
@Suite("Subagent transcript")
struct SubagentTranscriptTests {
    private static func message(_ id: String) -> NativeThreadMessage {
        NativeThreadMessage(entryID: id, role: "assistant", blocks: [NativeThreadBlock(kind: .text, text: id)])
    }

    @Test func aFreshNewestPageKeepsTheOlderPagesAlreadyLoaded() {
        let current = ["a", "b", "c", "d"].map(Self.message)
        let page = NativeSubagentTranscript(runID: "r", messages: ["c", "d", "e"].map(Self.message), olderCursor: "c", earlierCount: 2)
        let spliced = SubagentTranscriptModel.splice(current, newest: page)
        #expect(spliced.messages.map(\.entryID) == ["a", "b", "c", "d", "e"])
        #expect(!spliced.replaced)
    }

    @Test func aPageThatDoesNotOverlapReplacesTheTranscript() {
        let current = ["a", "b"].map(Self.message)
        let page = NativeSubagentTranscript(runID: "r", messages: ["x", "y"].map(Self.message))
        let spliced = SubagentTranscriptModel.splice(current, newest: page)
        #expect(spliced.messages.map(\.entryID) == ["x", "y"])
        #expect(spliced.replaced)
    }

    /// A poll that moves only the run's counters (tokens, context fill, step, turns) leaves the transcript's turn list alone:
    /// one rebuilt list is a pass over every turn to lay out. A change to what it draws (the call in flight, the run
    /// finishing) redraws it.
    @MainActor
    @Test func aPollThatMovesOnlyTheRunsCountersLeavesTheTranscriptListAlone() {
        let transcript = SubagentTranscriptModel(), readout = TranscriptReadout()
        var run = ChildRun(runID: "r", label: "worker: restyle", state: "running", startedAt: 1_000, currentTool: "read", role: "worker")
        let before = InspectorTranscript(transcript: transcript, readout: readout, run: run)
        run.tokens = 4_000
        run.toolCalls = 9
        run.turns = 3
        run.contextPercent = 41
        run.step = ChildStep(index: 2, total: 5)
        run.paused = false
        run.summary = "Not yet."
        let counted = InspectorTranscript(transcript: transcript, readout: readout, run: run)
        #expect(before == counted, "counters are not part of the list")

        var calling = run
        calling.currentTool = "edit"
        #expect(InspectorTranscript(transcript: transcript, readout: readout, run: calling) != counted, "the call in flight is the list's tail")
        var finished = run
        finished.state = "complete"
        #expect(InspectorTranscript(transcript: transcript, readout: readout, run: finished) != counted)
        #expect(InspectorTranscript(transcript: transcript, readout: readout, run: nil) != counted)
        #expect(InspectorTranscript(transcript: SubagentTranscriptModel(), readout: readout, run: run) != counted, "another transcript is another list")
    }

    /// The run's task shows once, as the card's title; the transcript's first message hides only when it is that.
    @MainActor
    @Test func theFirstMessageThatIsTheTasksNameHidesBehindTheCardsTitle() {
        let task = NativeThreadMessage(entryID: "t", role: "user", blocks: [NativeThreadBlock(kind: .text, text: " restyle \n")])
        let turn = NativeTurn(id: "t", isUser: true, messages: [task])
        #expect(InspectorTranscript.isTask(turn, "restyle", earlier: 0))
        #expect(!InspectorTranscript.isTask(turn, "restyle", earlier: 2), "older pages mean this is not the first message")
        #expect(!InspectorTranscript.isTask(turn, "other", earlier: 0))
        #expect(!InspectorTranscript.isTask(turn, nil, earlier: 0), "a run no longer listed has no task to hide")
    }

    /// Subagents, MobileSubagent: the live tail continues the run's last turn, under its lines at
    /// their spacing, rather than standing a turn apart.
    @MainActor
    @Test(arguments: [
        ("lines", AppLayout.activitySpacing),
        ("prose", AppLayout.turnItemSpacing),
        ("parent", AppLayout.inspectorTurnSpacing),
        ("nothing", AppLayout.inspectorTurnSpacing),
    ])
    func theLiveTailContinuesTheLastTurn(_ last: String, gap: CGFloat) {
        let read = NativeThreadMessage(entryID: "gap-r", role: "toolResult", blocks: [], toolName: "read", toolCallID: "gap-r",
                                       argumentsText: #"{"path":"A.swift"}"#, status: "complete")
        let turn: NativeTurn? = switch last {
        case "lines": nativeTurns([Self.message("gap-p"), read]).last
        case "prose": nativeTurns([read, Self.message("gap-q")]).last
        case "parent": nativeTurns([NativeThreadMessage(entryID: "gap-u", role: "user", blocks: [])]).last
        default: nil
        }
        #expect(RunLiveTail.gap(after: turn) == gap)
    }
}
