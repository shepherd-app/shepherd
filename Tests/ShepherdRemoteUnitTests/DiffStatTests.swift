import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

@Suite("DiffStat")
struct DiffStatTests {
    @Test(arguments: [
        ([("a\nb", "b\na")], 0, 0, 1),
        ([("a", "a\nb\nc"), ("x\ny", "")], 2, 2, 2),
        ([("one\ntwo\nthree", "one\n2\nthree\nfour")], 2, 1, 1),
        ([("", "")], 0, 0, 1),
        ([("dup\ndup", "dup")], 0, 1, 1),
    ] as [([(String, String)], Int, Int, Int)])
    func countsLinesAsAMultisetDifference(edits: [(String, String)], added: Int, removed: Int, blocks: Int) {
        #expect(NativeDiffStat(edits: edits.map { (old: $0.0, new: $0.1) }) == NativeDiffStat(added: added, removed: removed, blocks: blocks))
    }

    @Test func diffTextUsesATrueMinusSign() {
        #expect(nativeDiffText(added: 58, removed: 41) == "+58 \u{2212}41")
    }
}
