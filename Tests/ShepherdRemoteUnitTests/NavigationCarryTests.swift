import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing

/// Characterizes the stacks and pane produced by a compact/regular layout switch.
@Suite struct NavigationCarryTests {
    private static let host = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let otherHost = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private static let ref = AgentRef(host: host, agent: AgentID(rawValue: "thread"))
    private static let other = AgentRef(host: otherHost, agent: AgentID(rawValue: "thread"))
    private static let thread = MobileRoute.thread(ref)

    struct Screen: Sendable {
        let route: MobileRoute
        var pane: PadSidePaneTab? = nil
    }

    private static let homeScreens: [Screen] = [
        .init(route: .home(.needsYou)),
        .init(route: .newThread(.compose(host: host))),
        .init(route: .subagents(.list(ref)), pane: .subagents),
        .init(route: .subagents(.run(ref, runID: "run")), pane: .subagents),
        .init(route: .review(.changes(ref, file: "README.md")), pane: .changes),
        .init(route: .review(.diff(ref, path: "README.md")), pane: .changes),
        .init(route: .review(.commit(ref))),
        .init(route: .search(.search(query: "acme"))),
        .init(route: .terminal(.panes(ref)), pane: .terminal),
        .init(route: .sidePane(.files(ref)), pane: .files),
        .init(route: .sidePane(.sideChat(ref)), pane: .sideChat),
        .init(route: .browser(.page(ref)), pane: .browser),
        .init(route: .forge(.list)),
    ]

    @Test(arguments: homeScreens)
    func homeScreensCarryAboveTheirThread(_ screen: Screen) {
        let pad = NavigationCarry.widen(tab: .home, path: [Self.thread, screen.route])
        let pane = NavigationCarry.takePaneScreens(selection: pad.selection, path: pad.path)
        let detail = pane?.path ?? pad.path
        let expected: [MobileRoute] = screen.pane == nil ? [screen.route] : []
        #expect(pad.selection == Self.ref)
        #expect(detail == expected)
        #expect(pane?.tab == screen.pane)
        #expect(pane?.route == (screen.pane == nil ? nil : screen.route))

        let phone = NavigationCarry.narrow(selection: pad.selection, path: detail, presented: nil)
        #expect(phone.tab == .home)
        // A pane converted on unfold is not pushed back into the compact stack.
        #expect(phone.path == [Self.thread] + expected)
    }

    struct TabScreen: Sendable {
        let tab: MobileTab
        let root: MobileRoute
        let route: MobileRoute
    }

    private static let tabScreens: [TabScreen] = [
        .init(tab: .designs, root: .padDesign(.list), route: .designs(.design(.init(host: host, design: .init(rawValue: "acme"))))),
        .init(tab: .designs, root: .padDesign(.list), route: .padDesign(.design(.init(host: host, design: .init(rawValue: "acme"))))),
        .init(tab: .projects, root: .projects(.list), route: .projects(.project(.init(home: .host(host), id: .init(rawValue: "acme"))))),
        .init(tab: .automations, root: .home(.automations), route: .automations(.detail(host: host, automation: .init(rawValue: "acme")))),
        .init(tab: .settings, root: .settings(.root), route: .settings(.appearance)),
        .init(tab: .settings, root: .settings(.root), route: .designs(.systems)),
    ]

    @Test(arguments: tabScreens)
    func nonHomeTabsAddAndRemoveTheirRoot(_ screen: TabScreen) {
        let path = [screen.route, .search(.search(query: "acme"))]
        let pad = NavigationCarry.widen(tab: screen.tab, path: path)
        #expect(pad.selection == nil)
        #expect(pad.path == [screen.root] + path)
        #expect(NavigationCarry.takePaneScreens(selection: pad.selection, path: pad.path) == nil)

        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: nil)
        #expect(phone.tab == screen.tab)
        #expect(phone.path == path)
    }

    struct ListDetail: Sendable {
        let tab: MobileTab
        let root: MobileRoute
        let detail: MobileRoute
        /// What the phone's stack holds once the detail is pushed.
        let narrowed: [MobileRoute]
    }

    private static let pull = ForgeItemRef(kind: .pullRequest, repo: "acme/payments", number: 31)
    private static let pullRoute = MobileRoute.forge(.pullRequest(host: host, ref: pull))
    private static let loop = MobileRoute.automations(.detail(host: host, automation: .init(rawValue: "acme")))

    private static let listDetails: [ListDetail] = [
        .init(tab: .home, root: .forge(.list), detail: pullRoute, narrowed: [.forge(.list), pullRoute]),
        .init(tab: .automations, root: .home(.automations), detail: loop, narrowed: [loop]),
        .init(tab: .settings, root: .settings(.root), detail: .settings(.instructions), narrowed: [.settings(.instructions)]),
    ]

    @Test(arguments: listDetails)
    func whatTheListShowedBesideItIsPushedOverIt(_ list: ListDetail) {
        let phone = NavigationCarry.narrow(selection: nil, path: [list.root], presented: nil, detail: [list.detail])
        #expect(phone.tab == list.tab)
        #expect(phone.path == list.narrowed)
        #expect(NavigationCarry.widen(tab: phone.tab, path: phone.path).path == [list.root, list.detail])

        let bare = NavigationCarry.narrow(selection: nil, path: [list.root], presented: nil)
        #expect(bare.path == (list.root.isTabRoot ? [] : [list.root]))
    }

    @Test(arguments: listDetails)
    func aDetailIsPushedOnlyOverItsOwnList(_ list: ListDetail) {
        let covered = [list.root, .search(.search(query: "acme"))]
        #expect(NavigationCarry.narrow(selection: nil, path: covered, presented: nil, detail: [list.detail]).path
                == NavigationCarry.narrow(selection: nil, path: covered, presented: nil).path)
        for other in Self.listDetails where other.root != list.root {
            #expect(NavigationCarry.narrow(selection: nil, path: [list.root], presented: nil, detail: [other.detail]).path
                    == NavigationCarry.narrow(selection: nil, path: [list.root], presented: nil).path)
        }
    }

    @Test func aFileBesideItsPullRequestIsPushedOverIt() {
        let file = MobileRoute.forge(.file(host: Self.host, ref: Self.pull, path: "README.md"))
        let phone = NavigationCarry.narrow(selection: nil, path: [.forge(.list)], presented: nil, detail: [Self.pullRoute, file])
        #expect(phone.path == [.forge(.list), Self.pullRoute, file])
    }

    @Test func aThreadAloneBecomesThePadSelectionAndBack() {
        let pad = NavigationCarry.widen(tab: .home, path: [Self.thread])
        #expect(pad.selection == Self.ref)
        #expect(pad.path.isEmpty)

        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: nil)
        #expect(phone.tab == .home)
        #expect(phone.path == [Self.thread])
    }

    @Test(arguments: [MobileTab.home, .designs])
    func emptyStackCarriesOnlyTheTabRoot(_ tab: MobileTab) {
        let pad = NavigationCarry.widen(tab: tab, path: [])
        #expect(pad.selection == nil)
        #expect(pad.path == (tab == .home ? [] : [.padDesign(.list)]))

        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: nil)
        #expect(phone.tab == tab)
        #expect(phone.path.isEmpty)
    }

    @Test func conversionUsesTheLastPushedThreadAndOnlyItsPaneSuffix() throws {
        let before = [MobileRoute.terminal(.panes(Self.other)), Self.thread, .browser(.page(Self.other))]
        let top = MobileRoute.review(.diff(Self.ref, path: "README.md"))
        let path = before + [.sidePane(.files(Self.ref)), top]
        let pane = try #require(NavigationCarry.takePaneScreens(selection: Self.other, path: path))
        #expect(pane.path == before)
        #expect(pane.tab == .changes)
        #expect(pane.route == top)

        let phone = NavigationCarry.narrow(selection: Self.other, path: pane.path, presented: nil)
        #expect(phone.path == [.thread(Self.other)] + before)
    }

    @Test func aNonPaneTopKeepsTheWholeStack() {
        let path = [Self.thread, .terminal(.panes(Self.ref)), .search(.search(query: "acme"))]
        let pad = NavigationCarry.widen(tab: .home, path: path)
        #expect(NavigationCarry.takePaneScreens(selection: pad.selection, path: pad.path) == nil)
        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: nil)
        #expect(phone.path == path)
    }

    @Test func aNonHomeOwnerDropsTheEarlierPadStack() {
        let path: [MobileRoute] = [.home(.needsYou), .home(.more), .settings(.root), .designs(.systems)]
        let phone = NavigationCarry.narrow(selection: Self.ref, path: path, presented: nil)
        #expect(phone.tab == .settings)
        #expect(phone.path == [.designs(.systems)])
    }

    @Test func anOrdinarySheetIsNotReplacedByAPush() {
        let pad = NavigationCarry.widen(tab: .home, path: [])
        let sheet = MobileRoute.newThread(.compose(host: Self.host))
        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: sheet)
        #expect(phone.path.isEmpty)
        #expect(phone.search == nil)
    }

    @Test func paletteFromSettingsCarriesSettingsAndOpensSearchInHome() throws {
        let path: [MobileRoute] = [.settings(.appearance)]
        let pad = NavigationCarry.widen(tab: .settings, path: path)
        let phone = NavigationCarry.narrow(selection: pad.selection, path: pad.path, presented: .search(.palette(query: "acme")))
        #expect(phone.tab == .settings)
        #expect(phone.path == path)
        let search = try #require(phone.search)
        #expect(search == .search(.search(query: "acme")))
        #expect(MobileTab.landing(of: search, from: phone.tab) == .home)
    }

    /// Go to (⌘P) folds to the same search screen, its query kept.
    @Test func goToFoldsToSearchWithItsQuery() {
        let phone = NavigationCarry.narrow(selection: Self.ref, path: [], presented: .search(.goTo(query: "router")))
        #expect(phone.search == .search(.search(query: "router")))
    }

    @Test func aForgottenHostsRoutesDoNotComeBackOnFold() {
        let pad = NavigationCarry.widen(tab: .home, path: [Self.thread, .review(.commit(Self.ref)), .thread(Self.other)])
        let detail = NavigationCarry.removing(host: Self.host, from: pad.path)
        // Forget clears the selected thread separately from the path.
        let phone = NavigationCarry.narrow(selection: nil, path: detail, presented: nil)
        #expect(phone.tab == .home)
        #expect(phone.path == [.thread(Self.other)])
        let widenedAgain = NavigationCarry.widen(tab: phone.tab, path: phone.path)
        #expect(widenedAgain.selection == Self.other)
        #expect(widenedAgain.path.isEmpty)
    }

    // MARK: Orchestrators

    private static let chat = MobileRoute.projects(.orchestrator(host: host))
    private static let work = MobileRoute.projects(.orchestratorWork(host: host))
    private static let record = MobileRoute.projects(.orchestratorRecord(host: host))

    /// Unfolding makes the conversation the detail's root; folding puts it back under what was read over it.
    @Test(arguments: [[chat], [chat, work], [chat, work, record], [chat, record]])
    func anOrchestratorsConversationGoesWithTheWindow(path: [MobileRoute]) throws {
        let wide = NavigationCarry.widen(tab: .projects, path: path)
        let taken = try #require(NavigationCarry.takeOrchestrator(path: wide.path))
        #expect(taken.host == Self.host && taken.path == Array(path.dropFirst()))
        let phone = NavigationCarry.narrow(selection: nil, orchestrator: taken.host, path: taken.path, presented: nil)
        #expect(phone.tab == .projects && phone.path == path)
    }

    @Test func aRecordIsPushedOnlyWhereItHasNoRoomBesideTheChat() {
        func drill(_ path: [MobileRoute], beside: Bool = false, inspecting: Bool) -> [MobileRoute] {
            NavigationCarry.drillIn(path, host: Self.host, beside: beside, inspecting: inspecting)
        }
        #expect(drill([Self.chat], inspecting: true) == [Self.chat, Self.record])
        #expect(drill([Self.chat, Self.work], inspecting: true) == [Self.chat, Self.work, Self.record], "over Work, so Back returns there")
        #expect(drill([Self.chat, Self.work, Self.record], inspecting: true) == [Self.chat, Self.work, Self.record], "once")
        #expect(drill([Self.chat, Self.work, Self.record], inspecting: false) == [Self.chat, Self.work])
        #expect(drill([Self.chat, Self.work, Self.record], beside: true, inspecting: true) == [Self.chat])
        #expect(drill([], inspecting: true) == [Self.record], "iPad's chat is the root, not on the stack")
    }
}
