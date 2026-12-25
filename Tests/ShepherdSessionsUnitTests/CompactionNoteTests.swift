import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

@Suite("Which compaction a saved summary came from")
struct CompactionNoteTests {
    /// Codex's summaries all read alike, so a second compaction must not rename the first divider.
    @Test func summariesThatReadAlikeAreToldApartByTime() throws {
        let notes = try [(1000.0, NativeCompactionReason.manual), (2000.0, .threshold)].map { time, reason in
            let data = Data(#"{"summary":"Codex compacted the conversation.","timestamp":\#(time)}"#.utf8)
            let result = try JSONDecoder().decode(RPCCompactionResult.self, from: data)
            return RPCThreadState.CompactionNote(summary: result.summary ?? "", reason: reason, result: result)
        }
        for (time, reason) in [(1000.0, NativeCompactionReason.manual), (2000.0, .threshold)] {
            #expect(RPCThreadState.compactionNote(notes, summary: "Codex compacted the conversation.", timestamp: time)?.reason == reason)
        }
    }

    /// pi sends no time, and its summaries differ.
    @Test func aSummaryWithNoTimeIsMatchedByItsWords() {
        let notes = [RPCThreadState.CompactionNote(summary: "Kept the plan.", reason: .manual, result: RPCCompactionResult())]
        #expect(RPCThreadState.compactionNote(notes, summary: "Kept the plan.", timestamp: 5)?.reason == .manual)
    }
}
