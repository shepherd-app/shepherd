import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import Testing
@testable import ShepherdApp

/// `/btw <question>` (SlashBtw): what the composer takes as one, and the question it hands the side chat.
@Suite("/btw")
@MainActor
struct SlashBtwTests {
    @Test(arguments: [
        ("/btw why does the retry back off?", "why does the retry back off?"),
        ("  /BTW   why?  ", "why?"),
        ("/btw\nwhat does\nthis do?", "what does\nthis do?"),
        ("/btw\twhy?", "why?"),
        ("/btw", ""),
        ("/btw   ", ""),
        ("/btwx why", nil),
        ("btw why", nil),
        ("why /btw", nil),
        ("/review", nil),
        ("/bt", nil),
    ] as [(String, String?)])
    func aDraftStartingWithBtwIsASideQuestion(draft: String, question: String?) {
        #expect(SlashBtw.parse(draft) == question)
    }

    @Test func itsMenuRowSaysWhatItDoesAndTakesAQuestion() {
        let row = SlashMatchCache.row(SlashBtw.command)
        #expect(row.name == "btw" && row.arguments == "<question>" && row.tag == "side chat")
        // The iPhone and iPad's list tags it the same.
        #expect(NativeSlashMatches.tag(SlashBtw.command) == "side chat")
    }
}
