import ShepherdUI
import Testing
@testable import ShepherdApp

/// The side pane's strip and its header button (PaneStates): only the tabs Shepherd has, their
/// counts and pi's dots, labels dropping under 480pt, and the button's dot while the strip is out
/// of sight.
@Suite("Side pane")
struct SidePaneTests {
    /// iPhone and iPad name the tabs they share with the Mac: one missing there would be a blank tab here.
    @Test func everyTabHasANameAndAGlyph() {
        for tab in SidePaneTab.allCases {
            #expect(!tab.title.isEmpty && !tab.systemImage.isEmpty, "\(tab.rawValue)")
        }
    }

    @Test func theStripShowsOnlyTheTabsShepherdHas() {
        #expect(SidePaneTab.allCases == [.changes, .browser, .pullRequest, .subagents, .files, .design, .sideChat])
        #expect(SidePaneTabs.items(news: [], changedFiles: nil).map(\.title) == ["Changes", "Browser", "Files"],
                "Subagents waits for a first run; Files is always shown")
        #expect(SidePaneTabs.items(news: [], changedFiles: nil, browser: false).map(\.title) == ["Changes", "Files"],
                "a remote thread on a host with no tunnels (an older one) has no Browser, as before")
        #expect(SidePaneTabs.items(news: [], changedFiles: 2, subagents: (1, .running)).map(\.title)
                == ["Changes", "Browser", "Files", "Subagents"])
        #expect(SidePaneTab.tabs(browser: true) == [.changes, .browser, .files, .subagents])
        #expect(SidePaneTab.tabs(browser: false) == [.changes, .files, .subagents])
    }

    @Test func pullRequestFollowsChangesWithItsNumberOnlyWhileTheBranchHasOne() throws {
        #expect(SidePaneTab.tabs(browser: true, pullRequest: true) == [.changes, .pullRequest, .browser, .files, .subagents])
        let items = SidePaneTabs.items(news: [], changedFiles: 5, pullRequest: 31)
        #expect(items.map(\.title) == ["Changes", "Pull request", "Browser", "Files"])
        let tab = try #require(items.first { $0.id == "pullRequest" })
        #expect(tab.badge == "#31" && tab.count == nil && tab.shortcut == "⌃3")
        #expect(!SidePaneTabs.items(news: [], changedFiles: 5).contains { $0.id == "pullRequest" })
    }


    /// ThreadBoardPane: Design follows Browser only while a board is open in it, on ⌃6, with the nib.
    @Test func designFollowsTheBrowserOnlyWhileABoardIsOpenInIt() throws {
        #expect(SidePaneTab.tabs(browser: true, design: true) == [.changes, .browser, .design, .files, .subagents])
        let items = SidePaneTabs.items(news: [], changedFiles: 2, design: true)
        #expect(items.map(\.title) == ["Changes", "Browser", "Design", "Files"])
        let tab = try #require(items.first { $0.id == "design" })
        #expect(tab.systemImage == "pencil.tip" && tab.shortcut == "⌃6" && tab.count == nil)
        #expect(!SidePaneTabs.items(news: [], changedFiles: 2).contains { $0.id == "design" })
    }

    /// `/btw`: Side chat comes last, on ⌃7, only while the thread has a side chat.
    @Test func sideChatComesLastOnlyWhileTheThreadHasOne() throws {
        #expect(SidePaneTab.tabs(browser: true, sideChat: true) == [.changes, .browser, .files, .subagents, .sideChat])
        let items = SidePaneTabs.items(news: [], changedFiles: 2, subagents: (1, .running), sideChat: true)
        #expect(items.map(\.title) == ["Changes", "Browser", "Files", "Subagents", "Side chat"])
        let tab = try #require(items.last)
        #expect(tab.id == "sideChat" && tab.shortcut == "⌃7" && tab.count == nil && tab.systemImage == "bubble.left.and.bubble.right")
        #expect(!SidePaneTabs.items(news: [], changedFiles: 2).contains { $0.id == "sideChat" })
    }

    @Test func theBrowserTabCarriesPisDotAndTheFirstTabsNewsLeads() throws {
        let tab = try #require(SidePaneTabs.items(news: [.browser], changedFiles: 3).first { $0.id == "browser" })
        #expect(tab.news && tab.count == nil, "the page the agent opened lights the Browser tab")
        let browserOnly = SidePaneTab.button(open: false, inspecting: false, news: [.browser]).news
        let browserAndChanges = SidePaneTab.button(open: false, inspecting: false, news: [.browser, .changes]).news
        let changesOnly = SidePaneTab.button(open: false, inspecting: false, news: [.changes]).news
        #expect(browserOnly != nil && changesOnly != nil && browserOnly != changesOnly, "the dot says which tab has news")
        #expect(browserAndChanges == changesOnly, "the first tab's news leads")
    }



    @Test(arguments: [
        // open, inspecting, news → lit, dot
        (false, false, false, false, nil),
        (false, false, true, false, "Agent opened a review in Changes"),
        (true, false, false, true, nil),
        // The strip is on screen: its tab says it, not the button.
        (true, false, true, true, nil),
        // An inspected run covers the strip.
        (true, true, true, true, "Agent opened a review in Changes"),
        (false, true, false, true, nil),
    ] as [(Bool, Bool, Bool, Bool, String?)])
    func theHeaderButtonLightsWhileThePaneShowsAndTakesTheDotWhileTheStripIsHidden(
        open: Bool, inspecting: Bool, news: Bool, lit: Bool, dot: String?
    ) {
        let button = SidePaneTab.button(open: open, inspecting: inspecting, news: news ? [.changes] : [])
        #expect(button.isOn == lit)
        #expect(button.news == dot)
    }
}
