import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestKit
import Testing
@testable import ShepherdApp

@Suite("Palette search")
struct PaletteSearchTests {
    private func item(_ title: String, _ section: PaletteItem.Section = .commands, subtitle: String? = nil) -> PaletteItem {
        PaletteItem(id: "\(section).\(title)", kind: .action(title), section: section, title: title, subtitle: subtitle)
    }

    /// One row per section, so scope and idle filtering are visible by title.
    private var everySection: [PaletteItem] {
        PaletteItem.Section.allCases.map { item("\($0)", $0) }
    }

    // MARK: Idle list and scopes

    /// The idle list is actions, not destinations — otherwise it is the whole sidebar again.
    @Test func theIdleListShowsCommandsThisThreadAndSubagentsOnly() {
        #expect(PaletteSearch.filter(everySection, query: "").map(\.section) == [.commands, .thisThread, .subagents])
    }

    @Test func whitespaceOnlyQueriesAreIdle() {
        #expect(PaletteSearch.filter(everySection, query: "  \t").map(\.section) == [.commands, .thisThread, .subagents])
    }

    @Test(arguments: [
        (PaletteItem.Scope.all, [PaletteItem.Section.commands, .thisThread, .subagents]),
        (.commands, [.commands, .thisThread]),
        (.agents, [.subagents, .agents, .spaces, .conversations]),
        (.goTo, [.agents, .projects, .spaces, .files]),
    ])
    func eachScopeListsItsSectionsWhenIdle(scope: PaletteItem.Scope, sections: [PaletteItem.Section]) {
        #expect(PaletteSearch.filter(everySection, query: "", scope: scope).map(\.section) == sections)
    }

    @Test func aQueryReachesDestinationsInTheAllScope() {
        let items = [item("New agent"), item("fix nightly", .agents), item("shepherd", .spaces)]
        #expect(PaletteSearch.filter(items, query: "ni").map(\.title) == ["fix nightly"])
        #expect(PaletteSearch.filter(items, query: "shep").map(\.title) == ["shepherd"])
    }

    @Test func theCommandsScopeNeverShowsDestinations() {
        let items = [item("new agent"), item("new-feature", .agents)]
        #expect(PaletteSearch.filter(items, query: "new", scope: .commands).map(\.title) == ["new agent"])
    }

    // MARK: Go to

    /// Go to (⌘P) is where to go: threads, then Projects, Spaces and files, each best match first
    /// (a name before a folder that only mentions it), and never a command.
    @Test func goToRanksThreadsProjectsAndFilesAndListsNoCommands() {
        let items = [
            item("Pay the invoices", .commands),
            item("Rename", .thisThread),
            item("router.swift", .files, subtitle: "Sources/Payments"),
            item("OldPayments.swift", .files, subtitle: "Sources"),
            item("PaymentsRouter.swift", .files, subtitle: "Sources"),
            item("Payments relaunch", .projects),
            item("fix payments webhook", .agents, subtitle: "shepherd · idle"),
            item("payments", .spaces, subtitle: "~/Developer/payments"),
            item("readme", .agents),
        ]
        #expect(PaletteSearch.filter(items, query: "pay", scope: .goTo).map(\.title) == [
            "fix payments webhook", "Payments relaunch", "payments", "PaymentsRouter.swift", "OldPayments.swift", "router.swift",
        ])
    }

    /// A short query can match a whole tree: Go to shows the best-ranked files up to the cap and
    /// every thread.
    @Test func goToCapsFileRowsButNotThreads() {
        let files = (0..<120).map { item("note\($0).md", .files, subtitle: "docs") }
        let threads = (0..<60).map { item("note thread \($0)", .agents) }
        let best = item("n.md", .files)
        for query in ["", "n"] {
            let rows = PaletteSearch.filter(threads + files + [best], query: query, scope: .goTo)
            #expect(rows.filter { $0.section == .files }.count == PaletteSearch.fileRowLimit)
            #expect(rows.filter { $0.section == .agents }.count == threads.count)
        }
        #expect(PaletteSearch.filter(files + [best], query: "n.md", scope: .goTo).first?.title == "n.md")
    }

    /// A file row names the file, and the folder it sits in under the thread's folder.
    @Test func fileRowsNameTheFileAndItsFolder() {
        let root = PaletteFilesRoot(agentID: AgentID(rawValue: "a"), path: "/work/shop")
        let rows = ShepherdViewModel.paletteFileItems(["/work/shop/Sources/Pay/Router.swift", "/work/shop/README.md"], in: root)
        #expect(rows.map(\.title) == ["Router.swift", "README.md"])
        #expect(rows.map(\.subtitle) == ["Sources/Pay", nil])
        #expect(rows.map(\.section) == [.files, .files])
        #expect(rows.first?.kind == .file(agentID: root.agentID, path: "/work/shop/Sources/Pay/Router.swift"))
    }

    /// The walk lists regular files under the folder as the Files tab spells their paths, leaves
    /// hidden entries and `node_modules` out, and stops at its limit.
    @Test func theFileWalkSkipsHiddenAndDependenciesAndStopsAtItsLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("palette-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["README.md", "Sources/App/Main.swift", ".env", ".git/HEAD", "node_modules/left-pad/index.js", "Sources/.hidden"] {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        #expect(Set(PaletteFiles.list(root: root.path)) == [root.path + "/README.md", root.path + "/Sources/App/Main.swift"])
        #expect(PaletteFiles.list(root: root.path, limit: 1).count == 1)
    }

    // MARK: Ranking

    @Test(arguments: [
        ("new", "new agent", 0),        // prefix
        ("", "anything", 0),            // empty query matches everything
        ("ag", "new agent", 1),         // word prefix
        ("gen", "new agent", 2),        // substring
        ("nwa", "new agent", 3),        // scattered subsequence
        ("MONO", "mono", 0),            // case-insensitive
        ("xyz", "new agent", nil),
        ("agentx", "new agent", nil),
    ] as [(String, String, Int?)])
    func rankPrefersPrefixThenWordThenSubstringThenScattered(query: String, title: String, rank: Int?) {
        #expect(PaletteSearch.rank(query: query, in: title) == rank)
    }

    @Test func betterMatchesSortFirstWithinASection() {
        let items = [item("nice echo"), item("honest"), item("open new"), item("new agent")]
        let titles = PaletteSearch.filter(items, query: "ne").map(\.title)
        #expect(titles == ["new agent", "open new", "honest", "nice echo"])
    }


    /// Subtitle context ("Shepherd · idle") can find a row, but a title hit always ranks above it.
    @Test func subtitleMatchesRankBelowTitleMatches() {
        let items = [
            item("Fix login", .agents, subtitle: "shepherd · idle"),
            item("shepherd docs", .agents, subtitle: "notes"),
        ]
        #expect(PaletteSearch.filter(items, query: "shepherd").map(\.title) == ["shepherd docs", "Fix login"])
    }

    /// Sections keep their fixed order even when a later section has a better match.
    @Test func sectionsStayGroupedRegardlessOfRank() {
        let items = [
            item("clear markers", .commands),     // substring "ar"
            item("archive", .agents),             // prefix "ar"
            item("dashboard", .thisThread),       // substring "ar"
        ]
        #expect(PaletteSearch.filter(items, query: "ar").map(\.section) == [.commands, .thisThread, .agents])
    }
}

@Suite("Palette child presentation")
struct PaletteChildPresentationTests {
    @Test(arguments: [false, true])
    func progressIsNotPresentationAndActivationResolvesTheCurrentPayload(remote: Bool) throws {
        let parent = AgentID(), host = UUID()
        let original = ChildRun(runID: "run", childIndex: 1, label: "Fix search", state: "running")
        func item(_ child: ChildRun, parentID: AgentID? = nil, hostID: UUID? = nil) -> PaletteItem {
            PaletteItem(id: "child.\(child.id)",
                        kind: remote ? .remoteChild(hostID: hostID ?? host, agentID: parentID ?? parent, child: child)
                            : .child(agentID: parentID ?? parent, child: child),
                        section: .subagents, title: child.label, subtitle: "parent · running 5m")
        }
        let before = item(original)
        var progress = original
        progress.tokens = 1234
        progress.toolCalls = 8
        progress.currentTool = "read"
        progress.sessionFile = "/tmp/new-attempt.jsonl"
        progress.attempt = "latest"
        #expect(before == item(progress))
        #expect(before.currentChild(in: [progress]) == progress, "activation must receive every latest field, not the ranked snapshot")
        #expect(before.currentChild(in: []) == nil)

        var changed = progress
        changed.label = "Fix palette"
        #expect(before != item(changed))
        changed = progress; changed.needsAttention = true
        #expect(before != item(changed), "status color changes even if supplied subtitle has not changed")
        changed = progress; changed.state = "complete"
        #expect(before != item(changed))
        changed = progress; changed.childIndex = 2
        #expect(before != item(changed))
        #expect(before.currentChild(in: [changed]) == nil, "another lane is not this run")
        changed = progress; changed.runID = "another-run"
        #expect(before != item(changed))
        #expect(before != item(progress, parentID: AgentID()))
        if remote { #expect(before != item(progress, hostID: UUID())) }

        var presentation = before
        presentation.subtitle = "parent · running 6m"
        #expect(before != presentation, "displayed duration remains searchable and live")
        presentation = before; presentation.shortcut = "⌘R"
        #expect(before != presentation)
        presentation = before; presentation.icon = "checkmark"
        #expect(before != presentation)
    }
}

/// The Terminal menu's commands in the palette, under This thread.
@MainActor
@Suite("Palette terminal commands")
struct PaletteTerminalCommandTests {
    private let keys = KeybindingsStore(store: ScratchDefaults())

    @Test func searchingTerminalFindsShowNewAndMaximize() {
        let items = ShepherdViewModel.terminalPaletteItems(shown: false, maximized: false, hasTerminals: true, keys: keys)
        let found = PaletteSearch.filter(items, query: "term", scope: .commands)
        #expect(found.map(\.title) == ["Show terminal", "New terminal", "Maximize terminal"])
        #expect(found.allSatisfy { $0.section == .thisThread })
        #expect(found.map(\.shortcut) == [keys.display(.toggleTerminal), keys.display(.newTerminal), keys.display(.maximizeTerminal)])
    }

    @Test(arguments: [
        (false, false, "Show terminal", "Maximize terminal"),
        (true, false, "Hide terminal", "Maximize terminal"),
        (true, true, "Hide terminal", "Restore terminal"),
    ])
    func theCommandsSayWhatTheyWillDo(shown: Bool, maximized: Bool, toggle: String, maximize: String) {
        let titles = ShepherdViewModel.terminalPaletteItems(shown: shown, maximized: maximized, hasTerminals: true, keys: keys).map(\.title)
        #expect(titles == [toggle, "New terminal", maximize])
    }

    /// With no terminal there is nothing to maximize; Show still opens one, and New is always there.
    @Test func withNoTerminalThereIsNothingToMaximize() {
        let items = ShepherdViewModel.terminalPaletteItems(shown: false, maximized: false, hasTerminals: false, keys: keys)
        #expect(items.map(\.title) == ["Show terminal", "New terminal"])
    }

    /// ⌘D opens a new terminal wherever the keyboard is, so the row always shows its chord.
    @Test func newTerminalShowsItsChordFromAnywhere() {
        for hasTerminals in [true, false] {
            let items = ShepherdViewModel.terminalPaletteItems(shown: true, maximized: false, hasTerminals: hasTerminals, keys: keys)
            #expect(items.first { $0.id == "action.newTerminal" }?.shortcut == "⌘D")
        }
    }

}

/// The results list is one flat run of single views: a header before each section's first
/// row, and every row keeping its place in the results (keyboard selection is by index).
@Suite("Palette entries")
struct PaletteEntryTests {
    private func item(_ id: String, _ section: PaletteItem.Section) -> PaletteItem {
        PaletteItem(id: id, kind: .action(id), section: section, title: id)
    }

    @Test func eachSectionGetsOneHeaderBeforeItsFirstRow() {
        let entries = PaletteEntry.entries([item("a", .commands), item("b", .commands), item("c", .agents)])
        #expect(entries.map(\.id) == ["section.\(PaletteItem.Section.commands.rawValue)", "a", "b",
                                      "section.\(PaletteItem.Section.agents.rawValue)", "c"])
    }

    @Test func rowsKeepTheirIndexInTheResults() {
        let entries = PaletteEntry.entries([item("a", .commands), item("b", .agents)])
        let indices = entries.compactMap { entry -> Int? in
            if case .row(let index, _, _) = entry { return index }
            return nil
        }
        #expect(indices == [0, 1])
    }

    /// Transcript matches follow the filtered rows except in the Commands scope, and the list
    /// is built from both at once.
    @Test(arguments: [(PaletteItem.Scope.all, ["new agent", "found"]), (.commands, ["new agent"])])
    func resultsAppendTranscriptMatchesOutsideTheCommandsScope(scope: PaletteItem.Scope, titles: [String]) {
        var found = item("found", .conversations)
        found.contentSnippet = "…the login redirect…"
        let results = PaletteResults(items: [item("new agent", .commands), item("fix", .agents)], query: "new", scope: scope,
                                     contentRows: [found])
        #expect(results.rows.map(\.title) == titles)
        #expect(results.entries.count == titles.count + Set(results.rows.map(\.section)).count)
    }

    /// The highlight is found once, when the list is built: a row carries its snippet split
    /// around the query's first match, case-insensitively.
    @Test(arguments: [
        ("REDIRECT", "…fix the ", "redirect", " loop…"),
        (" redirect ", "…fix the ", "redirect", " loop…"),
        ("absent", "…fix the redirect loop…", "", ""),
        ("", "…fix the redirect loop…", "", ""),
    ])
    func aSnippetIsSplitAroundTheQuery(query: String, before: String, match: String, after: String) throws {
        var found = item("found", .conversations)
        found.contentSnippet = "…fix the redirect loop…"
        let entry = try #require(PaletteEntry.entries([found], highlighting: query).last)
        guard case .row(_, _, let snippet) = entry else { Issue.record("expected a row"); return }
        #expect(snippet == PaletteSnippet("…fix the redirect loop…", term: query))
        #expect(snippet?.before == before && snippet?.match == match && snippet?.after == after)
    }


    /// The empty list never says "No matches" while transcripts are still being searched.
    @Test func theEmptyListSaysWhenConversationsAreStillBeingSearched() {
        #expect(PaletteCard.emptyText(query: "", searching: false) == "Nothing here yet")
        #expect(PaletteCard.emptyText(query: "zebra", searching: true) == "Searching conversations…")
        #expect(PaletteCard.emptyText(query: "zebra", searching: false) == "No matches")
    }
}

@Suite("Palette remote conversations", .timeLimit(.minutes(1)))
@MainActor
struct PaletteRemoteContentTests {
    /// Both hosts are asked before either answers, and the one that never does holds no rows back.
    @Test func aHostThatNeverAnswersDoesNotHoldBackAnother() async {
        let stuck = UUID(), quick = UUID(), agent = AgentID()
        let targets = [stuck, quick].map {
            SearchTarget(host: $0, hostName: "studio", agent: agent, title: "Fix login", status: .idle, space: nil,
                         online: true, searchable: true)
        }
        let (asked, askedContinuation) = AsyncStream.makeStream(of: UUID.self)
        let (answer, release) = AsyncStream<Void>.makeStream()
        let (rows, rowsContinuation) = AsyncStream.makeStream(of: [String].self)
        let (never, _) = AsyncStream<Void>.makeStream()
        let search = Task {
            await ShepherdViewModel.searchRemoteContent(targets, search: { target in
                askedContinuation.yield(target.host)
                if target.host == stuck {
                    for await _ in never {}
                    return nil
                }
                for await _ in answer {}
                return "…fix…"
            }, deliver: { rowsContinuation.yield($0.map(\.id)) })
        }
        var hosts: Set<UUID> = []
        for await host in asked {
            hosts.insert(host)
            if hosts.count == 2 { break }
        }
        release.finish()
        var delivered: [String] = []
        for await ids in rows {
            delivered = ids
            break
        }
        #expect(delivered == ["fuzzy.remoteAgent.\(quick.uuidString).\(agent.rawValue)"])
        search.cancel()
        await search.value
    }
}
