import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

struct SettingsDestination: View {
    let route: SettingsRoute

    var body: some View {
        switch route {
        case .root: SettingsScreen()
        case .fleet: FleetScreen()
        case .host(let id): HostEditorScreen(hostID: id)
        case .appearance: AppearanceScreen()
        case .models: ModelsScreen()
        case .agents: AgentsScreen()
        case .worktrees: WorktreesScreen()
        case .worktreeStorage: WorktreeStorageScreen()
        case .apps: AppsScreen()
        case .app(let host, let id): AppScreen(hostID: host, rowID: id)
        case .tools: ToolsScreen()
        case .slashCommands: SlashCommandsScreen()
        case .subagents: SubagentProfilesScreen()
        case .subagent(let file): SubagentProfileScreen(file: file)
        case .spaces: SpacesScreen()
        case .organizeSpaces: SpacesOrganizeScreen()
        case .space: SpacesScreen() // A legacy route doesn't identify the host to edit.
        case .spaceConfiguration(let host, let directory, let name, let section, let space):
            SpaceScreen(hostID: host, directory: directory, name: name, section: section, space: space)
        case .instructions: InstructionsScreen()
        case .instructionsFile(let file): InstructionsScreen(file: file)
        case .skills: SkillsScreen()
        case .skill(let name): SkillDetailScreen(name: name)
        case .skillResult(let skill): SkillResultScreen(skill: skill)
        case .skillsRepo(let repo): AddSkillsScreen(initialRepo: repo)
        case .hooks: HooksScreen()
        case .hookSources: HookSourcesScreen()
        // An older saved route to Harnesses opens Pi, where the providers moved.
        case .harnesses, .pi: PiScreen()
        case .kestrel: HarnessAccountScreen(engine: .kestrel)
        case .claude: HarnessAccountScreen(engine: .claude)
        case .codex(let host): HarnessAccountScreen(engine: .codex, hostID: host)
        case .muse(let host): MuseScreen(hostID: host)
        case .antigravity(let host): AntigravityScreen(hostID: host)
        case .experiments: ExperimentsScreen()
        case .dictation: DictationScreen()
        case .notifications: NotificationsScreen()
        case .diagnostics: DiagnosticsScreen()
        case .suggestion(let id): SuggestionScreen(id: id)
        }
    }
}

/// A page of Settings: pushed from the list on iPhone, shown beside it on iPad (iPadSettingsInstructions). Its words, order and
/// groups are `SettingsCatalog`'s, as the Mac's are; these are the values a window saves.
enum SettingsPage: String, CaseIterable, Hashable, Codable {
    case general, appearance, pi, kestrel, muse, claude, codex, antigravity, models, agents, instructions, skills, tools, hooks, spaces, git, apps, fleet, advanced, experiments

    /// nil for a page this app has no screen in the list for: the Mac's Keyboard, and the pages under another.
    init?(_ page: SettingsCatalog.Page) { self.init(rawValue: page.rawValue) }

    var catalog: SettingsCatalog.Page {
        switch self {
        case .general: .general
        case .appearance: .appearance
        case .pi: .pi
        case .kestrel: .kestrel
        case .muse: .muse
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        case .models: .models
        case .agents: .agents
        case .instructions: .instructions
        case .skills: .skills
        case .tools: .tools
        case .hooks: .hooks
        case .spaces: .spaces
        case .git: .git
        case .apps: .apps
        case .fleet: .fleet
        case .advanced: .advanced
        case .experiments: .experiments
        }
    }

    /// The list's groups, in order: a nil title is a group with no label.
    static let groups: [(title: String?, pages: [SettingsPage])] =
        SettingsCatalog.pageGroups(on: .mobile).map { ($0.title, $0.pages.compactMap(SettingsPage.init)) }

    static let allCases: [SettingsPage] = groups.flatMap(\.pages)

    var title: String { catalog.title }

    static func harness(_ engine: AgentEngine) -> SettingsPage {
        switch engine {
        case .muse: .muse
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        case .kestrel: .kestrel
        default: .pi
        }
    }

    func route(host: UUID?) -> SettingsRoute {
        switch self {
        case .muse: .muse(host: host)
        case .codex: .codex(host: host)
        case .antigravity: .antigravity(host: host)
        default: route
        }
    }

    /// Its screen on its own, as the phone pushes it.
    var route: SettingsRoute {
        switch self {
        case .general: .notifications
        case .appearance: .appearance
        case .pi: .pi
        case .kestrel: .kestrel
        case .claude: .claude
        case .muse: .muse(host: nil)
        case .codex: .codex(host: nil)
        case .antigravity: .antigravity(host: nil)
        case .models: .models
        case .agents: .agents
        case .instructions: .instructions
        case .skills: .skills
        case .tools: .tools
        case .hooks: .hooks
        case .spaces: .spaces
        case .git: .worktrees
        case .apps: .apps
        case .fleet: .fleet
        case .advanced: .diagnostics
        case .experiments: .experiments
        }
    }
}

extension EnvironmentValues {
    /// A Settings page shown beside the iPad's list rather than on its own: it keeps the bar's
    /// title inline, and opens another page in place.
    @Entry var settingsColumn = false
}
