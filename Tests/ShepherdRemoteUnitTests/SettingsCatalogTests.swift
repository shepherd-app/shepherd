import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// Settings' pages and rows, as the Mac, iPhone and iPad all draw them.
@Suite("Settings catalog")
struct SettingsCatalogTests {
    private typealias Row = SettingsCatalog.Row
    private typealias Group = SettingsCatalog.Group
    private typealias Page = SettingsCatalog.Page

    // MARK: Pages

    @Test func everyListedPageIsInOneGroupInOrder() {
        #expect(SettingsCatalog.pageGroups(on: .mac).flatMap(\.pages) == Page.allCases.filter { $0.parent == nil })
        #expect(SettingsCatalog.pageGroups(on: .mobile).flatMap(\.pages) == Page.allCases.filter { $0.parent == nil && $0 != .keyboard })
        #expect(SettingsCatalog.pageGroups(on: .mac).map(\.title) == [nil, "Harnesses", "Agents", "Work", nil])
        #expect(Set(Page.allCases.map(\.title)).count == Page.allCases.count)
    }

    // MARK: Rows

    @Test(arguments: Row.allCases)
    func aRowHasATitleAndAtMostAOneLineHint(row: SettingsCatalog.Row) {
        #expect(!row.title.isEmpty && !row.label.isEmpty)
        if let hint = row.hint {
            #expect(!hint.isEmpty && !hint.contains("\n") && !hint.contains(". ") && !hint.hasSuffix("."), "one line, not sentences: \(hint)")
            #expect(hint.count <= 60, "\(hint)")
        }
    }

    @Test(arguments: [Row.trimToolOutput, Row.deferTools])
    func aContextSwitchIsCalledWhatItSays(row: SettingsCatalog.Row) {
        #expect(row.label == row.title)
    }

    @Test func idsAreUniqueAndEveryRowIsDrawnOnce() {
        #expect(Set(Row.allCases.map(\.id)).count == Row.allCases.count)
        #expect(Group.allCases.flatMap { $0.rows() } == Row.allCases, "a page's rows come in one order, in one group each")
        #expect(Page.allCases.flatMap { SettingsCatalog.groups(on: $0) }.count == Group.allCases.count)
        for page in Page.allCases {
            let titles = SettingsCatalog.groups(on: page).flatMap { $0.rows() }.map(\.title)
            #expect(Set(titles).count == titles.count, "\(page.title) has two rows of one name")
        }
    }

    /// Fields that are not rows of the described pages: other pages' settings, the host's facts, and the removed ones older peers send.
    /// A field new to `HostSettings` fails here until it has a row or is named.
    private static let elsewhere: Set<String> = [
        "shepherdVersion", "piVersion", "backgroundService", "listenerPort", "listenerProblem", "listenerProblemDetail", "installedExtensions",
        "slashCommands", // the commands themselves; `hiddenSlashCommands` is what changes
        "goalsEnabled", "projectsEnabled", "orchestratorsEnabled", "designToolEnabled", "threadGroupsEnabled", // Experiments
        "harnesses", "skillsInSlashMenu",
        "fleetWeights", "fleetThreadsCanSend", "fleetThreadCap", "fleetUncommitted", "fleetSnapshotExcludes", "fleetCheckIgnores",
        "fleetAutoDispatch", "fleetBatteryCountsHalf",
        "goalCrossProviderEvaluation", "commitRemainingWork", "deleteLocalBranch", "mergePRAutomatically", "mergeMethod", "loopsEnabled",
        "updatePiDaily", "updateExtensionsDaily",
        "harnessOptions", // each harness page's own cards (`HarnessSettings`)
    ]

    @Test func everyFieldOfTheHostsSettingsHasARow() {
        let fields = Set(Mirror(reflecting: HostSettings()).children.compactMap(\.label))
        let rows = Set(Row.allCases.compactMap(\.setting))
        #expect(rows.isSubset(of: fields), "a row names a field that isn't there: \(rows.subtracting(fields))")
        #expect(fields == rows.union(Self.elsewhere))
        #expect(rows.isDisjoint(with: Self.elsewhere))
        let defaults = Mirror(reflecting: HostSettings.SubagentDefaults()).children.count
        #expect(Row.allCases.filter { $0.setting == "subagentDefaults" }.count == defaults - 1, "each subagent default has its row, but how many run, which is no longer a limit")
        #expect(Row.allCases.filter { $0.setting == nil } == [.profiles, .worktreeStorage])
    }

    /// A row is offered exactly where the host takes its change.
    @Test func aRowNeedsWhatItsChangeNeeds() {
        let changes: [(Row, HostSettingChange)] = [
            (.model, .defaultModel(nil)), (.thinking, .defaultThinking(.low)), (.speed, .defaultServiceTier(.fast)),
            (.shortText, .textGenerationModel(nil)), (.suggestedPrompts, .promptSuggestions(false)), (.imageDescriptions, .visionModel(nil)),
            (.sendQueued, .queueDelivery(.all)), (.threadsStartThreads, .threadsStartThreads(true)), (.threadPlace, .subThreadPlace(.worktree)),
            (.repoMCP, .mcpProjectConfig(true)), (.computerUse, .computerUseEnabled(true)), (.branchFrom, .worktreeBase(.head)),
            (.fetchFirst, .fetchBeforeCreating(false)), (.draftCommits, .generatePRDescriptions(false)), (.closeOnMerge, .closeOnMerge(true)),
            (.worktreeDelete, .worktreeDeleteAction(.ask)), (.commands, .slashCommand(name: "a", on: false)), (.compactAt, .compactAtPercent(80)),
            (.subagentModel, .subagentDefaults(.init())),
            (.subagentThinking, .subagentDefaults(.init())), (.subagentContext, .subagentDefaults(.init())),
        ] + Row.allCases.compactMap { row in row.bundled.map { (row, .bundledExtension(id: $0, on: true)) } }
        #expect(Set(changes.map(\.0)) == Set(Row.allCases.filter { $0.setting != nil }))
        for (row, change) in changes { #expect(row.capability == change.capability, "\(row)") }
    }

    @Test func choicesNameEveryValueOnce() {
        #expect(SettingsCatalog.queueChoices.map(\.1) == ["One per turn", "All at once"])
        #expect(Set(SettingsCatalog.queueChoices.map(\.0)) == Set(NativeQueueMode.allCases))
        #expect(Set(SettingsCatalog.threadPlaceChoices.map(\.0)) == Set(SpawnPlace.allCases))
        #expect(SettingsCatalog.branchChoices.map(\.0) == HostSettings.WorktreeBase.allCases)
        #expect(SettingsCatalog.worktreeDeleteChoices.map(\.0) == HostSettings.WorktreeDeleteAction.allCases)
        #expect(SettingsCatalog.worktreeDeleteChoices.map(\.1) == ["Ask", "Keep", "Remove"])
        #expect(SettingsCatalog.subagentContextChoices.map(\.0) == HostSettings.SubagentDefaults.Context.allCases)
        #expect(SettingsCatalog.compactAtChoices.map(\.1) == ["Default", "60%", "70%", "80%", "90%"])
        #expect(SettingsCatalog.subagentThinkingChoices.first?.1 == "Inherit parent")
        #expect(SettingsCatalog.thinkingChoices.map(\.1).contains("Extra high"))
    }

    // MARK: Which rows show

    private static func host(_ capabilities: [String] = RemoteProtocol.capabilities) -> SettingsHost {
        SettingsHost(id: UUID(), name: "Studio", client: nil, capabilities: Set(capabilities))
    }

    private static func settings(_ change: (inout HostSettings) -> Void = { _ in }) -> HostSettings {
        var settings = HostSettings(designToolEnabled: true, computerUseEnabled: true,
                                    bundledExtensions: SettingsCatalog.Row.allCases.compactMap { row in
                                        row.bundled.map { HostSettings.BundledExtension(id: $0, name: $0, on: true) }
                                    })
        change(&settings)
        return settings
    }

    @Test func rowsWaitForTheirSwitchAndTheirHost() {
        let all = SettingsCatalog.Shown(Self.settings(), on: Self.host())
        #expect(Row.allCases.allSatisfy(all.shows))
        let off = SettingsCatalog.Shown(Self.settings { settings in
            settings.designToolEnabled = false
            settings.computerUseEnabled = false
            settings.apply(.bundledExtension(id: "nativeSubagents", on: false))
        }, on: Self.host())
        #expect(Row.allCases.filter { !off.shows($0) }
            == [.designReferences, .computerUse, .subagentModel, .subagentThinking, .subagentContext])
        let bare = SettingsCatalog.Shown(Self.settings { $0.bundledExtensions = [] }, on: Self.host([]))
        #expect(Row.allCases.filter(bare.shows) == [.model, .thinking, .sendQueued, .worktreeStorage, .branchFrom, .fetchFirst, .draftCommits])
    }

    // MARK: Which Mac

    /// The fleet's own list decides: these and no others change every Mac.
    @Test func syncedRowsAreTheFleetsSettings() {
        let synced = Set(Row.allCases.filter { $0.reach == .everyMac }.compactMap(\.setting))
        #expect(synced == Set(Row.allCases.compactMap(\.setting)).intersection(FleetHostSetting.allCases.map(\.rawValue)))
        #expect(Row.allCases.filter { $0.reach == .everyMac && $0.setting == nil } == [.profiles])
    }

    @Test func searchFindsAHarnesssOwnRowsOnAHostThatHasThem() {
        for platform in [SettingsCatalog.Platform.mac, .mobile] {
            let titles = SettingsCatalog.entries(on: .codex, for: platform).map(\.title)
            #expect(titles.contains("Ask before acting") && titles.contains("Answer style"))
        }
        let older = SettingsCatalog.Shown(Self.settings(), on: Self.host([]))
        #expect(!SettingsCatalog.entries(on: .codex, for: .mobile, shown: older).map(\.title).contains("Ask before acting"))
    }

    @Test func aHarnessPageSaysWhichOfItsRowsChangeEveryMac() {
        #expect(SettingsCatalog.reachLine([], host: "Studio", sharing: true, options: HarnessSettings.settings(of: "kestrel"))
            == "The settings below change every Mac in Studio’s fleet.")
        #expect(SettingsCatalog.reachLine([], host: "Studio", sharing: true, options: HarnessSettings.settings(of: "claude"))
            == "The settings below change Studio only.")
    }

    @Test(arguments: [
        ([.newThreads, .smallJobs], "The settings below change every Mac in Studio’s fleet."),
        ([.queue, .childThreads, .subagentProfiles], "The settings below change Studio, except Send queued messages and Profiles, which change every Mac in its fleet."),
        ([.configuration, .shepherdTools], "The settings below change Studio only."),
        ([.storage, .newWorktrees, .workDone, .deleting],
         "The settings below change every Mac in Studio’s fleet, except Worktree storage, which changes Studio only."),
        ([.context, .subagents], "The settings below change Studio, except Compact at, which changes every Mac in its fleet."),
        ([.slashCommands], "The settings below change Studio only."),
    ] as [([SettingsCatalog.Group], String)])
    func aPageSaysWhichMacItChanges(groups: [SettingsCatalog.Group], line: String) {
        #expect(SettingsCatalog.reachLine(groups, host: "Studio", sharing: true) == line)
        #expect(SettingsCatalog.reachLine(groups, host: "Studio", sharing: false) == "The settings below change Studio only.",
                "a Mac that shares nothing changes itself")
        #expect(SettingsCatalog.reachLine(groups, host: "Studio", sharing: nil)?.contains("fleet") == false, "nothing is claimed before it says")
    }

    @Test func nothingIsSaidWhereNothingChanges() {
        #expect(SettingsCatalog.reachLine([], host: "Studio", sharing: true) == nil)
    }

    /// A Mac that predates harnesses draws its extensions on Tools, and a fleet shares their switches.
    @Test func anOlderMacsExtensionsAreNamed() {
        let groups = SettingsCatalog.olderHostGroups(on: .tools).filter { $0 != .slashCommands }
        #expect(SettingsCatalog.reachLine(groups, extensions: true, host: "Studio", sharing: true)
                == "The settings below change Studio, except Extensions, which change every Mac in its fleet.")
        #expect(SettingsCatalog.reachLine(groups, extensions: true, host: "Studio", sharing: false) == "The settings below change Studio only.")
    }

    @Test func anOlderMacsAccountsAreFoundWhereTheyAreDrawn() {
        func pages(_ title: String, accountsOnPi: Bool) -> Bool {
            SettingsCatalog.entries(on: .pi, for: .mobile, olderHost: true, accountsOnPi: accountsOnPi).contains { $0.title == title }
        }
        for title in ["Subscriptions", "API keys", "Switch accounts at a limit"] {
            #expect(pages(title, accountsOnPi: true) && !pages(title, accountsOnPi: false), "\(title)")
        }
    }

    // MARK: Search

    private static let pages: [(Page, SettingsCatalog.Platform)] = Page.allCases.flatMap { page in
        SettingsCatalog.Platform.allCases.filter(page.isOn).map { (page, $0) }
    }

    /// Search lists exactly the described rows a page draws, whatever the host has.
    @Test func searchFindsEachRowItsPageDrawsByTitle() {
        let shown = [SettingsCatalog.Shown.everything,
                     SettingsCatalog.Shown(Self.settings { $0.designToolEnabled = false }, on: Self.host()),
                     SettingsCatalog.Shown(Self.settings { $0.bundledExtensions = [] }, on: Self.host([]))]
        for shown in shown {
            for (page, platform) in Self.pages {
                let entries = SettingsCatalog.entries(on: page, for: platform, shown: shown)
                if platform == .mac || page.parent == nil {
                    #expect(entries.compactMap(\.row) == SettingsCatalog.groups(on: page).flatMap { $0.rows(shown) }, "\(page) \(platform)")
                }
                for entry in entries { #expect(entry.matches(entry.title.uppercased()), "\(entry.title)") }
            }
            for page in Page.allCases where page.isOn(.mobile) && page.parent == nil {
                let older = SettingsCatalog.entries(on: page, for: .mobile, shown: shown, olderHost: true)
                #expect(older.compactMap(\.row) == SettingsCatalog.olderHostGroups(on: page).flatMap { $0.rows(shown) }, "\(page), older host")
            }
        }
    }

    /// A page lists a title once, so a hit names one row.
    @Test func aPageListsATitleOnce() {
        for older in [false, true] {
            for (page, platform) in Self.pages {
                let titles = SettingsCatalog.entries(on: page, for: platform, olderHost: older).map(\.title)
                #expect(Set(titles).count == titles.count, "\(page) \(platform)")
            }
        }
    }

    /// The rows a client used to find and doesn't have.
    @Test func aClientFindsNoRowOnlyTheMacHas() {
        let titles = Page.allCases.flatMap { SettingsCatalog.entries(on: $0, for: .mobile) }.map(\.title)
        for title in ["Update automatically", "Phones and tablets", "Add a device", "Threads can send work to other Macs", "Text generation model", "Base branch"] {
            #expect(!titles.contains(title), "\(title)")
        }
        #expect(titles.contains("Branch from") && titles.contains("Describe images for"))
    }
}
