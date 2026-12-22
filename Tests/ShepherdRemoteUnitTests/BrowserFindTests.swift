import Foundation
import Testing
@testable import ShepherdRemote

/// Find in a page's state (the Mac and iPad bars share it): what the bar says for each answer
/// the page can give, and what a new query or a new document clears.
@Suite("Browser find")
@MainActor
struct BrowserFindTests {
    @Test func theCountTextFollowsThePagesAnswer() {
        let find = BrowserFind()
        #expect(find.countText.isEmpty, "no query, no count")

        find.query = "otter"
        #expect(find.countText.isEmpty, "a query not yet searched says nothing, not even no matches")

        find.record(found: false, total: 0, current: nil)
        #expect(find.countText == "No matches")

        find.record(found: true, total: 1, current: 1)
        #expect(find.countText == "1 of 1")

        find.record(found: true, total: 12, current: nil)
        #expect(find.countText == "12 matches")

        find.record(found: true, total: 12, current: 3)
        #expect(find.countText == "3 of 12")

        // A match the text count cannot see (a shadow tree): found, with no invented number.
        find.record(found: true, total: nil, current: nil)
        #expect(find.found && find.total == nil && find.countText == "Found")
    }

    @Test func aSearchRecordsWhatThePageAnswers() async {
        let find = BrowserFind()
        var cleared = 0
        func search(_ matched: Bool?, closed: Bool = false) async {
            await find.search(matches: { _ in matched }, count: { _ in [NSNumber(value: 3), NSNumber(value: 2)] },
                              clear: { cleared += 1 }, isClosed: { closed })
        }

        await search(true)
        #expect(cleared == 1 && !find.searched, "an empty query only clears the highlights")

        find.query = "otter"
        await search(true, closed: true)
        #expect(!find.searched, "a closed page records nothing")

        await search(true)
        #expect(find.countText == "2 of 3")

        await search(nil)
        #expect(find.countText == "No matches")
        #expect(cleared == 1)
    }

    @Test func aCurrentOutsideTheMatchesIsDropped() {
        let find = BrowserFind()
        find.query = "otter"
        find.record(found: true, total: 3, current: 4)
        #expect(find.current == nil)
        #expect(find.countText == "3 matches")
        find.record(found: true, total: 3, current: 0)
        #expect(find.current == nil)
        find.record(found: false, total: 3, current: 2)
        #expect(find.current == nil && find.total == 0, "not found: the total is 0, whatever was counted")
    }

    @Test func aNewQueryAndANewPageClearTheAnswerButKeepTheQuery() {
        let find = BrowserFind()
        find.query = "otter"
        find.record(found: true, total: 5, current: 2)

        find.resetForNewQuery()
        #expect(!find.found && find.total == nil && find.current == nil)
        #expect(find.query == "otter")

        find.record(found: true, total: 5, current: 2)
        find.pageChanged()
        #expect(!find.found && find.total == nil && find.current == nil)
        #expect(find.query == "otter", "a navigation keeps the query, as a browser's find bar does")
    }

    @Test func openingAndClosingTheBarKeepTheQuery() {
        let find = BrowserFind()
        find.query = "otter"
        find.record(found: true, total: 5, current: 2)

        find.open()
        #expect(find.isOpen && find.openRequests == 1)
        find.close()
        #expect(!find.isOpen && find.current == nil)
        #expect(find.query == "otter" && find.total == 5, "⌘G after closing still knows the last answer")

        find.open()
        #expect(find.openRequests == 2, "asked again, the bar takes the keyboard again")
    }
}
