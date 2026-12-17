import Testing
@testable import ShepherdApp

/// The Settings search field lists matching rows under their section and jumps to the first
/// section with a match.
@Suite("Settings search")
struct SettingsSearchTests {

    /// Sub-pages open from a page and highlight it in the nav.
    @Test func subPagesHighlightTheirParent() {
        #expect(SettingsSection.allCases.filter { $0.parent != nil } == [.subagents, .piSlashCommands])
        #expect(SettingsSection.subagents.navSelection == .agents)
        #expect(SettingsSection.piSlashCommands.navSelection == .tools)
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
        ("session naming", .models, ["Titles and commit messages"]),
        (".mcp.json", .tools, ["Also use a repo’s .mcp.json"]),
    ] as [(String, SettingsSection, [String])])
    func rowsMatchByKeyword(query: String, section: SettingsSection, rows: [String]) {
        #expect(section.matches(for: query) == rows)
    }

    /// Experiments lists the one row this Mac's host has where Projects was: Orchestrators (by name or what it does) on a host with
    /// the switch, Projects on an older host, neither before the host has answered.
    @Test func experimentsSearchFollowsTheHostsRowInProjectsPlace() {
        let experiments = SettingsSection.experiments
        #expect(experiments.matches(for: "engineers", experiment: .orchestrators) == ["Orchestrators"])
        #expect(experiments.matches(for: "Orchestrators", experiment: .orchestrators) == ["Orchestrators"])
        #expect(experiments.matches(for: "engineers", experiment: .projects).isEmpty)
        #expect(experiments.matches(for: "projects", experiment: .orchestrators).isEmpty)
        #expect(experiments.matches(for: "new project", experiment: .projects) == ["Projects"])
        #expect(experiments.matches(for: "new project", experiment: .none).isEmpty)
        #expect(!experiments.matches(for: "Experiments", experiment: .orchestrators).contains("Projects"))
        #expect(experiments.matches(for: "Experiments", experiment: .orchestrators).contains("Orchestrators"))
        #expect(!experiments.matches(for: "Experiments", experiment: .none).contains("Projects"))
        #expect(SettingsSection.hits(for: "engineers", experiment: .orchestrators).map(\.item) == ["Orchestrators"])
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
        #expect(SettingsSection.tools.matches(for: "lin", rows: ["linear", "notion"]) == ["linear"])
        #expect(SettingsSection.tools.matches(for: "stdio", rows: ["postgres"]) == ["Add server"])
        #expect(SettingsSection.fleet.matches(for: "lin").isEmpty)
    }



    /// There is no theme-sync setting anywhere: "theme" finds the Appearance row only.
    @Test func piThemeSyncIsNotASetting() {
        #expect(SettingsSection.allCases.allSatisfy { !$0.items.contains("Sync pi theme") })
        #expect(SettingsSection.appearance.matches(for: "theme") == ["Mode"])
    }

    @Test(arguments: ["", "   ", "zzzz-no-such-setting"])
    func emptyOrUnmatchedQueriesListNothing(query: String) {
        for section in SettingsSection.allCases {
            #expect(section.matches(for: query).isEmpty)
        }
    }
}
