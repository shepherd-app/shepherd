import Testing
import ShepherdRemote
@testable import ShepherdApp

/// The Settings search field lists matching rows under their section and jumps to the first
/// section with a match.
@Suite("Settings search")
struct SettingsSearchTests {
    /// Sub-pages open from a page and highlight it in the nav.
    @Test func subPagesHighlightTheirParent() {
        #expect(SettingsSection.allCases.filter { $0.parent != nil } == [.subagents, .piSlashCommands])
        #expect(SettingsSection.subagents.navSelection == .agents)
        #expect(SettingsSection.piSlashCommands.navSelection == .pi)
        #expect(SettingsSection.groups.flatMap(\.sections).count + 2 == SettingsSection.allCases.count)
    }

    /// A hit is named by its page and its title, so one title on two pages is two hits.
    @Test func hitsAreKeyedBySectionAndTitle() {
        let hits = SettingsSection.hits(for: "model")
        #expect(Set(hits.map(\.id)).count == hits.count)
        #expect(SettingsSearchHit(section: .models, item: "Instructions").id != SettingsSearchHit(section: .agents, item: "Instructions").id)
    }

    /// A server named like a toggle on its page ("Browser") is a hit of its own, and only it opens the server.
    @Test func aServerNamedLikeAToggleGetsItsOwnHit() {
        let hits = SettingsSection.hits(for: "browser", rows: [.tools: ["Browser"]]).filter { $0.section == .tools }
        #expect(hits.filter { $0.item == "Browser" }.count == 2)
        #expect(Set(hits.map(\.id)).count == hits.count)
        #expect(hits.filter(\.isServer).map(\.item) == ["Browser"])
    }

    @Test func everyPageListsItsRows() {
        for section in SettingsSection.allCases {
            #expect(!section.items.isEmpty, "\(section.title) has no searchable rows")
        }
    }

    /// A few keywords people search for that aren't row titles (the full table lives in the section items, not here).
    @Test(arguments: [
        ("SHELL", SettingsSection.appearance, ["Shell"]),
        ("dark", .appearance, ["Mode"]),
        ("zoom", .appearance, ["Text size"]),
        ("iphone", .fleet, ["Phones and tablets"]),
        ("registerCommand", .piSlashCommands, ["Extensions"]),
        ("session naming", .models, ["Short text"]),
        (".mcp.json", .tools, ["Also use a repo’s .mcp.json"]),
        ("tool_search", .pi, ["Load rarely used tools on demand"]),
        ("claude code", .hooks, [".claude/settings.json"]),
        ("sign in", .claude, ["Subscriptions"]),
        ("config.toml", .hooks, [".codex/hooks.json"]),
        ("full access", .codex, ["Codex", "Ask before acting"]),
        ("where they live", .subagents, ["Folder"]),
        ("agy", .antigravity, ["Antigravity"]),
    ] as [(String, SettingsSection, [String])])
    func rowsMatchByKeyword(query: String, section: SettingsSection, rows: [String]) {
        #expect(section.matches(for: query) == rows)
    }

    /// Experiments lists the one row this Mac's host has where Projects was: Orchestrators (by name or what it does) on a host with
    /// the switch, Projects on an older host, neither before the host has answered.
    @Test func experimentsSearchFollowsTheHostsRowInProjectsPlace() {
        let experiments = SettingsSection.experiments
        #expect(experiments.matches(for: "subthreads", experiment: .orchestrators) == ["Orchestrators"])
        #expect(experiments.matches(for: "Orchestrators", experiment: .orchestrators) == ["Orchestrators"])
        #expect(experiments.matches(for: "engineers", experiment: .projects).isEmpty)
        #expect(experiments.matches(for: "projects", experiment: .orchestrators).isEmpty)
        #expect(experiments.matches(for: "new project", experiment: .projects) == ["Projects"])
        #expect(experiments.matches(for: "new project", experiment: .none).isEmpty)
        #expect(!experiments.matches(for: "Experiments", experiment: .orchestrators).contains("Projects"))
        #expect(experiments.matches(for: "Experiments", experiment: .orchestrators).contains("Orchestrators"))
        #expect(!experiments.matches(for: "Experiments", experiment: .none).contains("Projects"))
        #expect(SettingsSection.hits(for: "dispatch", experiment: .orchestrators).map(\.item) == ["Orchestrators"])
    }

    /// Every row is found by its own title, in any case, so a new row can't be added unsearchable.
    @Test(arguments: SettingsSection.allCases)
    func everyRowIsFoundByItsOwnTitle(section: SettingsSection) {
        for item in section.items {
            #expect(section.matches(for: item.uppercased()).contains(item), "\(section) / \(item)")
        }
    }

    /// Searching the new feature's name finds its experiment, never the Spaces page that used to be called Projects.
    @Test func searchingProjectsFindsTheExperimentAndNotSpaces() {
        for query in ["projects", "new project"] {
            #expect(SettingsSection.allCases.filter { !$0.matches(for: query).isEmpty } == [.experiments], "\(query)")
        }
        #expect(SettingsSection.experiments.items.contains("Projects"))
    }

    /// Naming the page lists everything on it.
    @Test(arguments: SettingsSection.allCases)
    func matchingASectionTitleListsAllItsRows(section: SettingsSection) {
        #expect(section.matches(for: "  \(section.title.lowercased()) ") == section.items)
    }

    /// MCP servers' own rows are found by the server's name, after the page's rows.
    @Test func mcpServersAreFoundByName() {
        #expect(SettingsSection.hits(for: "lin", rows: [.tools: ["linear", "notion"]]).filter { $0.section == .tools }.map(\.item) == ["linear"])
        #expect(SettingsSection.hits(for: "stdio", rows: [.tools: ["postgres"]]).filter { $0.section == .tools }.map(\.item) == ["Add server"])
        #expect(SettingsSection.fleet.matches(for: "lin").isEmpty)
    }

    /// Pi's own settings are found on Pi, Shepherd's on Tools and Agents, each row on one page only.
    @Test func harnessOwnedRowsAreFoundOnPi() {
        for item in ["Subscription usage", "Extensions", "Commands in the / menu", "Compact at", "Trim old tool output",
                     "Load rarely used tools on demand", "Codemode", "Load MCP tools on demand", "Native subagents",
                     "Show subagent runs"] {
            #expect(SettingsSection.pi.items.contains(item), "\(item)")
            #expect(!SettingsSection.tools.items.contains(item) && !SettingsSection.agents.items.contains(item), "\(item)")
        }
        #expect(SettingsSection.agents.items == ["Send queued messages", "Threads can start threads", "Where they work", "Profiles"])
        #expect(SettingsSection.tools.items.contains("Terminals and agent tools"))
        #expect(!SettingsSection.general.matches(for: "agent").contains("Version"), "Version names no harness's version")
    }

    @Test func appendSystemIsOnlyOfferedOnPiAndScrollsToItsRow() throws {
        let hits = SettingsSection.hits(for: "append_system.md")
        let row = try #require(hits.first { $0.item == "APPEND_SYSTEM.md" })
        #expect(row.section == .pi)
        #expect(row.scrollTarget == PiSettings.instructionsID)
        #expect(!hits.contains { $0.section == .instructions })
        #expect(SettingsSection.instructions.items == ["AGENTS.md", "History"])
        #expect(SettingsSection.pi.matches(for: "system prompt").contains(row.item))
        #expect(SettingsSection.pi.matches(for: "history").contains(row.item))
    }

    /// "subagent" lists Pi's switches, Agents' Profiles and a space's profiles (SplitSearch), and a Pi hit lands at its group.
    @Test func subagentSearchListsEachPagesOwnRows() {
        let hits = SettingsSection.hits(for: "subagent").map { "\($0.section.navSelection.title) / \($0.item)" }
        #expect(hits == ["Pi / Native subagents", "Pi / Show subagent runs", "Agents / Profiles", "Spaces / Subagent profiles"])
        #expect(SettingsSearchHit(section: .pi, item: "Native subagents").scrollTarget == PiSettings.subagentsID)
        #expect(SettingsSearchHit(section: .pi, item: "Extensions").scrollTarget == ExtensionsSettingsGroup.scrollID)
        #expect(SettingsSearchHit(section: .pi, item: "Codemode").scrollTarget == PiSettings.contextID)
        #expect(SettingsSearchHit(section: .tools, item: "Browser").scrollTarget == nil)
    }

    /// There is no theme-sync setting anywhere: "theme" finds the Appearance row only.
    @Test func piThemeSyncIsNotASetting() {
        #expect(SettingsSection.allCases.allSatisfy { !$0.items.contains("Sync pi theme") })
        #expect(SettingsSection.appearance.matches(for: "theme") == ["Mode"])
    }

    /// The saved page values are the app's own and never change with the catalog's.
    @Test func savedPagesKeepTheirValues() {
        #expect(SettingsSection.allCases.map(\.rawValue) == ["general", "appearance", "keyboard", "pi", "kestrel", "muse", "claude", "codex", "antigravity", "models", "agents",
                                                             "instructions", "skills", "tools", "hooks", "projects", "worktrees", "apps", "fleet",
                                                             "advanced", "experiments", "subagents", "piSlashCommands"])
        for section in SettingsSection.allCases { #expect(SettingsSection(section.page) == section) }
    }

    /// A row this Mac's switches keep off its page is not found, and one they put there is.
    @Test func searchFollowsTheSwitchesOnThisMac() {
        let off = SettingsCatalog.Shown(designTool: false, computerUse: false, nativeSubagents: false)
        let on = SettingsCatalog.Shown(designTool: true, computerUse: true, nativeSubagents: true)
        for (query, section) in [("design_get", SettingsSection.tools), ("computer use", .tools)] {
            #expect(section.matches(for: query, shown: off).isEmpty, "\(query)")
        }
        #expect(SettingsSection.tools.matches(for: "computer use", shown: on) == ["Computer use"])
        #expect(SettingsSection.tools.matches(for: "design_get", shown: on) == ["Design references"])
        #expect(SettingsSection.pi.matches(for: "concurrency", shown: on).isEmpty, "how many helpers run has no limit to set")
    }

    @Test func experimentsFindsEveryRowItsPageDraws() {
        #expect(SettingsSection.experiments.matches(for: "dictation") == ["Dictation"])
        #expect(SettingsSection.experiments.matches(for: "thread groups") == ["Thread groups"])
    }

    @Test(arguments: ["", "   ", "zzzz-no-such-setting"])
    func emptyOrUnmatchedQueriesListNothing(query: String) {
        for section in SettingsSection.allCases {
            #expect(section.matches(for: query).isEmpty)
        }
    }
}
