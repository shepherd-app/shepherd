import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdApp
@testable import ShepherdSidebar

/// Issues & PRs' sidebar list and store, over a stub transport: sections in order, each item once,
/// folded on-demand sections, the empty list, search and pasted links, pins.
@MainActor
struct ForgeStoreTests {
    static let repo = "acme/payments"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func pull(_ number: Int, _ title: String = "PR", checks: ForgeChecksState = .none, team: String? = nil) -> PullRequestSummary {
        PullRequestSummary(ref: ForgeItemRef(kind: .pullRequest, repo: repo, number: number), title: title, author: "baily",
                           updatedAt: now.addingTimeInterval(-7_200), state: .open, checks: checks, headRef: "h", baseRef: "main", team: team)
    }

    static func list(_ sections: [ForgeSection]) -> ForgeList {
        ForgeList(kind: .pullRequest, repo: repo, viewer: "baily", sections: sections)
    }

    static func items(_ list: ForgeList?, open: Set<ForgeSectionID> = [], results: ForgeList? = nil,
                      selection: ForgeItemRef? = nil) -> [ForgeListItem] {
        ForgeStore.items(list: list, kind: .pullRequest, open: open, loading: [], results: results, browsing: results != nil, filter: ForgeFilter(text: "q"), selection: selection,
                         repoName: "payments", now: now)
    }

    @Test func sectionsListEachItemOnceAndFoldOnDemandSections() {
        let list = Self.list([
            ForgeSection(id: .authored, pullRequests: [Self.pull(31, checks: .failing), Self.pull(30)]),
            ForgeSection(id: .reviewRequested, pullRequests: [Self.pull(31), Self.pull(29)]),
        ])
        let items = Self.items(list, selection: ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 30))
        #expect(items.map(\.id) == ["header.authored", "pullRequest:acme/payments#31", "pullRequest:acme/payments#30",
                                    "header.reviewRequested", "pullRequest:acme/payments#29", "more.teamReview", "more.closed"])
        guard case .header(_, let title, let count, _) = items[3], case .row(let failing) = items[1], case .row(let picked) = items[2] else {
            Issue.record("unexpected items"); return
        }
        #expect(title == "Needs my review" && count == 1)
        // Your own pull request: no author, and only its failing checks marked.
        #expect(failing.mark == .dot(.failed) && failing.byline == "#31 · 2h")
        #expect(picked.selected && !failing.selected)
        #expect(ForgeStore.count(list) == 3)
    }

    @Test func anOpenedTeamSectionNamesItsTeamAndCanFoldAgain() {
        let list = Self.list([ForgeSection(id: .authored, pullRequests: [Self.pull(31)]),
                              ForgeSection(id: .teamReview, pullRequests: [Self.pull(24, team: "ledger")])])
        let items = Self.items(list, open: [.teamReview])
        #expect(items.contains(.header(id: "teamReview", title: "Needs my team's review · ledger", count: 1, section: .teamReview)))
        #expect(!items.contains { $0.id == "more.teamReview" })
        // The team's rows don't count toward the switch.
        #expect(ForgeStore.count(list) == 1)
    }

    @Test func anEmptyListSaysSoAboveItsOnDemandSections() {
        let items = Self.items(Self.list([ForgeSection(id: .authored)]))
        #expect(items.map(\.id) == ["empty", "more.teamReview", "more.closed"])
        guard case .empty = items.first else { Issue.record("an empty list says so, not shows a bare header"); return }
    }

    /// A section GitHub didn't answer keeps its header, says why and offers Try again; the list
    /// doesn't claim nothing is waiting.
    @Test func aFailedSectionSaysWhyAmongTheOthers() {
        let list = Self.list([ForgeSection(id: .authored, error: ForgeError(.timedOut, "GitHub gave up on the request (HTTP 502).")),
                              ForgeSection(id: .reviewRequested)])
        let items = Self.items(list)
        #expect(items.map(\.id) == ["header.authored", "failed.authored", "more.teamReview", "more.closed"])
        #expect(items[1] == .failed(.authored, message: "GitHub gave up on the request (HTTP 502).", loading: false))
    }

    @Test func searchResultsReplaceTheSections() {
        let results = Self.list([ForgeSection(id: .results, pullRequests: [Self.pull(12)])])
        #expect(Self.items(Self.list([]), results: results).map(\.id) == ["header.results", "pullRequest:acme/payments#12"])
        #expect(Self.items(Self.list([]), results: Self.list([])) == [.message("No matches for “q”")])
    }

    @Test func mergingAnOnDemandSectionKeepsTheListsOrder() {
        let list = Self.list([ForgeSection(id: .authored), ForgeSection(id: .closed)])
        let merged = ForgeStore.merging(ForgeSection(id: .teamReview), into: list, kind: .pullRequest, repo: Self.repo)
        #expect(merged.sections.map(\.id) == [.authored, .teamReview, .closed])
    }

    @Test(.timeLimit(.minutes(1))) func aPastedLinkOpensItsItemAndOtherWordsSearch() async {
        var seen: [RemoteForgeRequest] = []
        let sidebarAsked = Signal()
        let store = ForgeStore { request in
            seen.append(request)
            switch request {
            case .repos: return .success(.repos([ForgeRepo(nameWithOwner: Self.repo, path: "/tmp/payments")]))
            case .list(let kind, _, _): return .success(.list(ForgeList(kind: kind, repo: Self.repo, sections: [])))
            case .browse: return .success(.list(Self.list([ForgeSection(id: .results, pullRequests: [Self.pull(7)])])))
            case .sidebar:
                sidebarAsked.fire()
                return .failure(.signedOut)
            case .issue: return .failure(ForgeError(.notFound, "No issue 34."))
            default: return .success(.ok)
            }
        }
        await store.start()
        // start() leaves the sidebar's read to itself: it is asked before the searches below.
        await sidebarAsked.wait()
        // Every repository until one is picked.
        #expect(store.repo == nil && store.path(of: Self.repo) == "/tmp/payments")
        #expect(seen.contains(.list(kind: .pullRequest, repo: ForgeList.allRepos, sections: ForgeSectionID.defaults(for: .pullRequest))))

        store.query = "refund"
        await store.submitSearch()
        await store.browseTask?.value
        #expect(seen.last == .browse(kind: .pullRequest, repo: ForgeList.allRepos, filter: ForgeFilter(text: "refund"), after: nil))
        #expect(store.items.map(\.id) == ["header.results", "pullRequest:acme/payments#7"])

        await store.selectRepo(Self.repo)
        await store.browseTask?.value
        #expect(seen.contains(.browse(kind: .pullRequest, repo: Self.repo, filter: ForgeFilter(text: "refund"), after: nil)))
        store.query = ""
        #expect(!store.browsing, "clearing the search goes back to what's waiting on you")

        store.query = "https://github.com/acme/payments/issues/34#issuecomment-1"
        await store.submitSearch()
        #expect(store.selection == ForgeItemRef(kind: .issue, repo: Self.repo, number: 34))
        #expect(store.kind == .issue && store.query.isEmpty)
        #expect(store.detailError?.code == .notFound)
    }

    @Test func aBrowseLoadsMoreUntilItsLastPage() async {
        var seen: [RemoteForgeRequest] = []
        let store = ForgeStore { request in
            seen.append(request)
            guard case .browse(_, _, _, let after) = request else { return .failure(.signedOut) }
            var list = Self.list([ForgeSection(id: .results, pullRequests: after == nil ? [Self.pull(1)] : [Self.pull(1), Self.pull(2)])])
            list.next = after == nil ? "page2" : nil
            return .success(.list(list))
        }
        store.filter.author = "mara"
        #expect(store.browsing)
        await store.browseTask?.value
        #expect(store.items.map(\.id) == ["header.results", "pullRequest:acme/payments#1", "loadMore"])
        await store.loadBrowse(more: true)
        #expect(store.items.map(\.id) == ["header.results", "pullRequest:acme/payments#1", "pullRequest:acme/payments#2"])
        let count = seen.count
        await store.loadBrowse(more: true)
        #expect(seen.count == count, "no page after the last")
        store.clearFilters()
        #expect(!store.browsing && store.filter == ForgeFilter())
    }

    @Test func pinningKeepsTheNeedsYouCount() async {
        let ref = ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 31)
        let pin = ForgePinnedItem(pin: ForgePin(ref: ref, title: "Add refund events", pinnedAt: Self.now))
        let store = ForgeStore { request in
            switch request {
            case .sidebar: .success(.sidebar(ForgeSidebar(pins: [], needsYou: 3)))
            case .setPinned: .success(.sidebar(ForgeSidebar(pins: [pin], needsYou: 0)))
            default: .failure(.ghMissing)
            }
        }
        await store.loadSidebar()
        await store.perform(.setPinned(ref: ref, title: "Add refund events", pinned: true))
        #expect(store.isPinned(ref) && store.sidebar?.needsYou == 3)
    }

    /// The sidebar's searches are slow and nothing on the page needs them: a first open lists
    /// without its answer.
    @Test(.timeLimit(.minutes(1))) func openingThePageDoesntWaitForTheSidebar() async {
        let host = StubHost()
        host.sidebarHold = Signal()
        let store = ForgeStore { await host.answer($0) }
        await store.start()
        #expect(store.reposLoaded && store.items.contains { $0.id == "pullRequest:acme/payments#31" })
        #expect(store.pullRequest?.ref.number == 31, "the first row is open")
        #expect(store.sidebar == nil, "the sidebar's answer is still held")
        host.sidebarHold?.fire()
    }

    @Test(.timeLimit(.minutes(1))) func openingAPinDoesntWaitForTheSidebar() async {
        let host = StubHost()
        let store = ForgeStore { await host.answer($0) }
        await store.start()
        await store.loadSidebar()
        #expect(store.pullRequest?.ref.number == 31 && store.sidebar?.needsYou == 1)
        host.sidebarHold = Signal()
        host.needsYou = 2
        let pin = ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 30)
        await store.start(opening: pin)
        await store.open(pin)
        #expect(store.pullRequest?.ref == pin)
        #expect(store.sidebar?.needsYou == 1, "the sidebar's answer is still held")
        host.sidebarHold?.fire()
    }

    /// The host reads the pins as the request starts: an answer from before a pin is asked for again.
    @Test(.timeLimit(.minutes(1))) func aPinMadeDuringASidebarReadOutlivesTheOldAnswer() async {
        let host = StubHost()
        let hold = Signal()
        host.sidebarHold = hold
        let store = ForgeStore { await host.answer($0) }
        let ref = ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 31)
        let read = Task { await store.loadSidebar() }
        await host.sidebarAsked.wait()
        #expect(await store.perform(.setPinned(ref: ref, title: "PR", pinned: true)))
        host.sidebarHold = nil
        hold.fire()
        await read.value
        #expect(store.isPinned(ref), "the old answer had no pins")
        #expect(host.sidebarReads == 2 && store.sidebar?.needsYou == 1)
    }

    /// A pin sent before the sidebar is read and answered while it is, whichever answers first.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aPinOnItsWayWhenASidebarReadStartsStays(sidebarFirst: Bool) async {
        let host = StubHost()
        let (sidebarHold, pinHold) = (Signal(), Signal())
        host.sidebarHold = sidebarHold
        host.pinHold = pinHold
        let store = ForgeStore { await host.answer($0) }
        let ref = ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 31)
        let pin = Task { await store.perform(.setPinned(ref: ref, title: "PR", pinned: true)) }
        await host.pinAsked.wait()
        let read = Task { await store.loadSidebar() }
        await host.sidebarAsked.wait()
        host.sidebarHold = nil
        if sidebarFirst {
            sidebarHold.fire()
            await read.value
            pinHold.fire()
            #expect(await pin.value)
        } else {
            pinHold.fire()
            #expect(await pin.value)
            sidebarHold.fire()
            await read.value
        }
        #expect(store.isPinned(ref) && store.sidebar?.needsYou == 1)
        #expect(host.sidebarReads == (sidebarFirst ? 1 : 2), "only an answer the pin overtook is asked for again")
    }

    @Test func damagedPinsKeepTheirNoteAndTheNeedsYouCountThroughARefusedChange() async {
        let ref = ForgeItemRef(kind: .pullRequest, repo: Self.repo, number: 31)
        let note = "Pinned items can't be read."
        let store = ForgeStore { request in
            switch request {
            case .sidebar: .success(.sidebar(ForgeSidebar(pins: [], needsYou: 3, pinsProblem: note)))
            case .setPinned: .failure(ForgeError(.failed, note))
            default: .failure(.ghMissing)
            }
        }
        await store.loadSidebar()
        #expect(store.sidebar?.pinsProblem == note && store.sidebar?.needsYou == 3)
        #expect(await store.perform(.setPinned(ref: ref, title: "t", pinned: true)) == false)
        #expect(store.actionError?.message == note && !store.isPinned(ref))
        #expect(store.actionTitle == "Couldn't pin", "a file on the host, not GitHub")
        #expect(await store.perform(.setPinned(ref: ref, title: "t", pinned: false)) == false)
        #expect(store.actionTitle == "Couldn't unpin")
        #expect(await store.perform(.comment(ref: ref, body: "x")) == false)
        #expect(store.actionTitle == nil, "another refusal keeps its own title")
        // A section that can't be read says so in its place, not in the banner.
        await store.toggleSection(.closed)
        #expect(store.actionError?.code == .ghMissing && store.items.contains { $0.id == "failed.closed" })
        #expect(store.sidebar?.pinsProblem == note && store.sidebar?.needsYou == 3)
    }

    @Test func theNoteSitsUnderPinnedWhileItsPinsCantBeRead() {
        let items = SidebarLists().items(collapsed: [], showsProjects: false, forgePinsProblem: "x")
        #expect(items == [.header(.pinned, count: 0, collapsed: false), .forgePinsProblem("x")])
        #expect(SidebarLists().items(collapsed: [.pinned], showsProjects: false, forgePinsProblem: "x") == [.header(.pinned, count: 0, collapsed: true)])
        #expect(SidebarLists().items(collapsed: [], showsProjects: false).isEmpty)
    }

    @Test func aPinsPreviewSaysWhatItWaitsOn() {
        var pull = Self.pull(31, "Add refund events", checks: .failing)
        pull.reviewDecision = .changesRequested
        pull.thread = ForgeThreadLink(agentID: AgentID(), title: "Add refund events", running: true)
        let item = ForgePinnedItem(pin: ForgePin(ref: pull.ref, title: "old", pinnedAt: Self.now), pullRequest: pull)
        let row = SidebarForgePin(item, viewer: "baily")
        #expect(row.title == "Add refund events" && row.tag == "changes" && row.tagTone == .failed && row.place == "payments #31")
        #expect(row.badge != nil, "a pull request that was read shows its state")
        #expect(row.lines.count == 3 && row.lines.last?.text.contains("Add refund events") == true,
                "it says what it waits on: the review, the checks, and the thread working on it")
        // A pin the host couldn't read shows its number and nothing else.
        let unread = SidebarForgePin(ForgePinnedItem(pin: ForgePin(ref: pull.ref, title: "old", pinnedAt: Self.now)), viewer: nil)
        #expect(unread.tag == "#31" && unread.badge == nil && unread.lines.isEmpty && unread.title == "old")
    }

    @Test func pinnedForgeItemsJoinPinnedUnderOneHeader() {
        let ref = ForgeItemRef(kind: .issue, repo: Self.repo, number: 34)
        let pin = SidebarForgePin(ForgePinnedItem(pin: ForgePin(ref: ref, title: "Partial refunds", pinnedAt: Self.now)), viewer: nil)
        let items = SidebarLists().items(collapsed: [], showsProjects: false, forgePins: [pin])
        #expect(items == [.header(.pinned, count: 1, collapsed: false), .forgePin(pin)])
        #expect(SidebarLists().items(collapsed: [.pinned], showsProjects: false, forgePins: [pin]) == [.header(.pinned, count: 1, collapsed: true)])
    }

}

/// Fires once; waiting ends then, or when the test is cancelled (its time limit), so a wait that
/// never ends fails instead of hanging.
@MainActor
private final class Signal {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func fire() { continuation.finish() }
    func wait() async { for await _ in stream {} }
}

/// A host with two open pull requests. Like `ForgeService`, it reads the pins as a sidebar request
/// starts; `sidebarHold` and `pinHold` hold the answers of requests made while they are set.
@MainActor
private final class StubHost {
    var pins: [ForgePinnedItem] = []
    var needsYou = 1
    var sidebarHold: Signal?
    var pinHold: Signal?
    let sidebarAsked = Signal()
    let pinAsked = Signal()
    private(set) var sidebarReads = 0

    func answer(_ request: RemoteForgeRequest) async -> Result<RemoteForgeResult, ForgeError> {
        switch request {
        case .repos: return .success(.repos([ForgeRepo(nameWithOwner: ForgeStoreTests.repo, path: "/tmp/payments")]))
        case .list(.pullRequest, _, _):
            return .success(.list(ForgeStoreTests.list([ForgeSection(id: .authored, pullRequests: [ForgeStoreTests.pull(31), ForgeStoreTests.pull(30)])])))
        case .list(let kind, let repo, _): return .success(.list(ForgeList(kind: kind, repo: repo, sections: [])))
        case .pullRequest(let ref): return .success(.pullRequest(PullRequestDetail(summary: ForgeStoreTests.pull(ref.number), createdAt: ForgeStoreTests.now, body: "")))
        case .sidebar:
            sidebarReads += 1
            let answer = ForgeSidebar(pins: pins, needsYou: needsYou)
            sidebarAsked.fire()
            await sidebarHold?.wait()
            return .success(.sidebar(answer))
        case .setPinned(let ref, let title, let pinned):
            // Held before the change is saved: a sidebar read meanwhile finds the old pins.
            pinAsked.fire()
            await pinHold?.wait()
            pins.removeAll { $0.pin.ref == ref }
            if pinned { pins.insert(ForgePinnedItem(pin: ForgePin(ref: ref, title: title, pinnedAt: ForgeStoreTests.now)), at: 0) }
            return .success(.sidebar(ForgeSidebar(pins: pins, needsYou: 0)))
        default: return .failure(.ghMissing)
        }
    }
}
