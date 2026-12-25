import SwiftUI
import ShepherdUI
import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Settings is a modal over the window (`SettingsOverlay`). A 220pt nav on `bgBase` (search on ⌘F,
/// the pages in three groups, no icons) beside one centered 620pt column; Spaces fills the detail
/// area. Esc goes up a level: a sub-page to its parent, a page out of Settings.
///
/// Everything here is wired: a row exists only if changing it changes the app.
struct SettingsView: View {
    var vm: ShepherdViewModel
    var kestrelPreview: [HostProviderStatus]? = nil
    private var themes: ThemeManager { .shared }
    @State private var searchText: String
    @State private var toast: SHToast?

    /// `search` starts the field with words in it, for previews of a search.
    init(vm: ShepherdViewModel, kestrelPreview: [HostProviderStatus]? = nil, search: String = "") {
        self.vm = vm
        self.kestrelPreview = kestrelPreview
        _searchText = State(initialValue: search)
    }
    @FocusState private var searchFocused: Bool
    /// The `settingsScrollTarget`s laid out on the page.
    @State private var laidOutTargets: Set<String> = []

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The search's hits; a server found by name is a hit on Tools.
    private var hits: [SettingsSearchHit] { SettingsSection.hits(for: query, rows: [.tools: vm.mcp.rows.map(\.name)], experiment: vm.experimentsSwitchRow,
                                                                      shown: vm.settings.catalogShown) }

    /// Pages with a hit, or whose name matches; every page when not searching.
    private var matchingSections: [SettingsSection] {
        func offers(_ section: SettingsSection) -> Bool {
            (vm.settingsSection == section && vm.harnessSettingsHostID != nil)
                || vm.settings.harnessRows.contains { $0.id == section.rawValue }
        }
        let pages = SettingsSection.allCases.filter { ![.muse, .codex, .antigravity].contains($0) || offers($0) }
        guard !query.isEmpty else { return pages }
        let hit = Set(hits.map(\.section))
        return pages.filter { hit.contains($0) || $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        HStack(spacing: 0) {
            nav
            SHHairline(.vertical, width: SHSettingsNavMetrics.borderWidth)
            detail
        }
        .background(Color.sh.bgWindow)
        .overlay {
            if vm.settingsSection == .projects, vm.projects.showingBrowser,
               let project = vm.projects.selected, let removal = vm.projectCookies.pending {
                ProjectBrowserSettings(model: vm.projectCookies, project: project, scope: vm.cookieScope(for: project)).confirmation(removal)
            }
            if vm.settingsSection == .projects, vm.projects.selected != nil, vm.projects.pending != nil,
               vm.projects.category == .pi, !vm.projects.showingSettingsJSON, !vm.projects.showingBrowser, !vm.projects.showingHooks {
                SpaceSettingsLeaveDialog(model: vm.projects)
            }
            if vm.settingsSection == .projects, let project = vm.projects.selected,
               vm.projects.category == .skills, !vm.projects.showingBrowser, !vm.projects.showingHooks {
                SpaceResourceDialogs(projects: vm.projects, project: project)
            }
        }
        .preferredColorScheme(themes.mode.colorScheme)
        .onChange(of: searchText) { Self.showFirstMatch(of: matchingSections, in: vm) }
        .background {
            // ⌘F focuses the search field.
            Button("Search settings") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            // Esc: out of a sub-page, or out of Settings. Invisible; VoiceOver still finds the way back.
            Button("Back to Shepherd") { goBack() }
                .keyboardShortcut(.escape, modifiers: [])
                .buttonStyle(.plain)
                .foregroundStyle(.clear)
        }
    }

    private var nav: some View {
        let hits = self.hits
        let matching = Set(matchingSections.map(\.navSelection))
        let groups = SettingsSection.groups.map { group in
            (title: group.title, sections: group.sections.filter { matching.contains($0) })
        }.filter { !$0.sections.isEmpty }
        return VStack(alignment: .leading, spacing: 0) {
            SHSettingsSearchField("Search", text: $searchText, placement: .navigation)
                .focused($searchFocused)
                .padding(.horizontal, SHSettingsNavMetrics.sidePadding)
                .padding(.top, SHSettingsNavMetrics.topPadding)
                .padding(.bottom, SH.Space.m)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: SHSettingsNavMetrics.groupGap) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 0) {
                            if let title = group.title {
                                SHSectionHeader(title, style: .settingsNav)
                                    .padding(.horizontal, SH.Space.m)
                                    .padding(.bottom, SHSettingsNavMetrics.groupHeaderBottom)
                                    .frame(height: SHSettingsNavMetrics.groupHeaderHeight, alignment: .bottomLeading)
                            }
                            ForEach(group.sections) { section in
                                SHSettingsNavRow(section.title, selected: vm.settingsSection.navSelection == section,
                                                 attention: section == .pi && vm.piSignInNeedsAttention) {
                                    navigate(to: section)
                                }
                                if !query.isEmpty {
                                    ForEach(hits.filter { $0.section.navSelection == section }) { hit in
                                        SettingsSearchHitRow(hit: hit) {
                                            // A server found by name opens with its row open.
                                            vm.mcpOpenServer = hit.isServer && vm.mcp.entry(hit.item) != nil ? hit.item : nil
                                            navigate(to: hit.section)
                                            // A hit far down a long page (Pi's) lands at its group.
                                            if let target = hit.scrollTarget { vm.settingsScrollTarget = target }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if groups.isEmpty {
                        Text("No matching settings")
                            .font(.sh(.caption))
                            .foregroundStyle(Color.sh.textTertiary)
                            .padding(.horizontal, SH.Space.m)
                            .padding(.top, SH.Space.xs)
                    }
                }
                .padding(.horizontal, SHSettingsNavMetrics.sidePadding)
                .padding(.bottom, SH.Space.l)
            }
            .scrollIndicators(.hidden)
        }
        .disabled((vm.settingsSection == .projects && (vm.projectCookies.pending != nil || vm.projectCookies.clearing)) ||
                  (vm.settingsSection == .subagents && ((vm.subagentDefinitions.busy && vm.subagentDefinitions.editing) || vm.subagentDefinitions.confirmation != nil)))
        .accessibilityHidden((vm.settingsSection == .projects && vm.projectCookies.pending != nil) ||
                             (vm.settingsSection == .subagents && vm.subagentDefinitions.confirmation != nil))
        .frame(width: SHSettingsNavMetrics.width - SHSettingsNavMetrics.borderWidth)
        .background(Color.sh.bgGlass.ignoresSafeArea())
    }

    private func navigate(to section: SettingsSection) {
        if [.muse, .codex, .antigravity].contains(section), vm.settingsSection == section, vm.harnessSettingsHostID != nil { return }
        vm.harnessSettingsHostID = nil
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave { vm.settingsSection = section } }
        else { vm.settingsSection = section }
    }

    /// The drill-in the current page has open (an editor, a skill, a server, a space): its parent's
    /// title and how to close it. Esc and the "‹" button both go through it.
    private var drill: (parent: String, close: () -> Void)? {
        switch vm.settingsSection {
        case _ where vm.editingInstructions: (vm.settingsSection.title, {
            vm.instructions.editing = false
            if vm.settingsSection == .pi { vm.settingsScrollTarget = PiSettings.instructionsID }
        })
        case .subagents where vm.subagentDefinitions.editing: ("Profiles", { vm.subagentDefinitions.back() })
        case .skills where vm.skillsOpenSkill != nil: ("Skills", { vm.skillsOpenSkill = nil })
        case .experiments where vm.experimentsPage != nil: ("Experiments", { vm.experimentsPage = nil })
        case .tools where vm.mcpOpenServer != nil: ("Tools", { vm.mcpOpenServer = nil })
        default: nil
        }
    }

    /// Esc: the guards the Back row had, then up to the parent page, or out of Settings.
    private func goBack() {
        if vm.projectCookies.pending != nil { vm.projectCookies.pending = nil; return }
        guard !vm.projectCookies.clearing else { return }
        if vm.settingsSection == .projects, vm.projects.selected != nil {
            if !vm.projects.saving && !vm.projects.resources.saving { Task { await vm.projects.stepBack() } }
            return
        }
        if let drill { drill.close(); return }
        let leave = {
            if let parent = vm.settingsSection.parent { vm.settingsSection = parent } else { vm.showSettings = false }
        }
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave(leave) } else { leave() }
    }

    /// Searching shows the first page with a match when the current one has none. It lands at
    /// once: the page cross-fades when it is picked, never per keystroke.
    static func showFirstMatch(of sections: [SettingsSection], in vm: ShepherdViewModel) {
        guard let first = sections.first, !sections.contains(vm.settingsSection) else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        if vm.settingsSection == .subagents && vm.subagentDefinitions.dirty { return }
        withTransaction(instant) { vm.settingsSection = first }
    }

    /// The page: every Settings page is this host's own; Fleet shares the content that crosses hosts.
    /// The "‹ Parent" link's words, on a sub-page or a drill-in; nil on a page in the nav.
    private var backTitle: String? { drill?.parent ?? vm.settingsSection.parent?.title }

    @ViewBuilder private var page: some View {
        if let back = backTitle {
            VStack(alignment: .leading, spacing: 0) {
                Button { goBack() } label: {
                    HStack(spacing: SH.Space.xs) {
                        Image(systemName: "chevron.left").font(.system(size: SHSettingsControlMetrics.popupChevronSize + 2, weight: .semibold))
                        Text(back).font(.shSans(SHSettingsControlMetrics.segmentTextSize))
                    }
                    .foregroundStyle(Color.sh.textSecondary)
                    .frame(height: AppLayout.settingsGroupHeaderHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .shFocusRing(radius: SH.Radius.xs, color: .sh.running)
                .accessibilityLabel("Back to \(back)")
                // The board lifts the link into the column's top margin: it sits `settingsUpLinkLift` above the
                // column's top, and the page starts `settingsUpLinkDrop` below it. `detail` takes the lift off its
                // top margin so the link is laid out there, not offset: an offset link draws outside the column's
                // content shape, and a click on it hits nothing.
                .padding(.bottom, AppLayout.settingsUpLinkLift + AppLayout.settingsUpLinkDrop - AppLayout.settingsGroupHeaderHeight)
                localPage
            }
        } else {
            localPage
        }
    }

    @ViewBuilder private var localPage: some View {
        switch vm.settingsSection {
        case .general: GeneralSettings(vm: vm)
        case .appearance: AppearanceSettings(vm: vm)
        case .keyboard: KeyboardSettings(vm: vm)
        case .kestrel: HarnessAccountSettings(vm: vm, preview: kestrelPreview).id(vm.harnessSettingsHostID)
        case .claude: HarnessAccountSettings(vm: vm, engine: .claude).id(vm.harnessSettingsHostID)
        case .muse: HarnessAccountSettings(vm: vm, engine: .muse).id(vm.harnessSettingsHostID)
        case .codex: HarnessAccountSettings(vm: vm, engine: .codex).id(vm.harnessSettingsHostID)
        case .antigravity: AntigravitySettings(vm: vm).id(vm.harnessSettingsHostID)
        case .pi where vm.harnessSettingsHostID != nil:
            HarnessAccountSettings(vm: vm, engine: .pi).id(vm.harnessSettingsHostID)
        case .models: SettingsPage(title: SettingsCatalog.Page.models.title) { AgentModelGroups(pi: vm.pi, settings: vm.settings) }
        case .pi where vm.editingInstructions: InstructionsSettings(model: vm.instructions)
        case .pi: PiSettings(pi: vm.pi, yourPi: vm.yourPi, auth: vm.piAuth, instructions: vm.instructions, settings: vm.settings,
                             slashSummary: vm.slashCommands.presentation.summary,
                             openExtensions: { vm.settingsScrollTarget = ExtensionsSettingsGroup.scrollID },
                             openExtension: { vm.settingsScrollTarget = ExtensionsSettingsGroup.rowScrollID($0) },
                             manageSlashCommands: { vm.settingsSection = .piSlashCommands })
        case .agents: AgentSettings(settings: vm.settings, profiles: vm.subagentDefinitions.definitions.map(\.name)) { vm.settingsSection = .subagents }
        case .subagents: SubagentsSettings(model: vm.subagentDefinitions, settings: vm.settings)
        case .instructions: InstructionsSettings(model: vm.instructions)
        case .skills: SkillsSettings(vm: vm, model: vm.skills, toast: $toast)
        case .tools: ToolsSettings(vm: vm, store: vm.mcp, settings: vm.settings, toast: $toast)
        case .piSlashCommands: SlashCommandsSettings(model: vm.slashCommands, settings: vm.settings)
        case .hooks: HooksSettings(model: vm.hooks, harnesses: vm.settings.harnessRows)
        case .projects: ProjectsSettings(vm: vm, model: vm.projects)
        case .worktrees: WorktreeSettings(client: vm.localHost?.settingsClient)
        case .apps: AppsSettings(vm: vm, model: vm.apps)
        case .fleet:
            FleetSettings(model: vm.fleet, serviceKeepsRunning: vm.backgroundServiceStatus?.keepsAgentsRunning,
                          serve: FleetServe(isOn: Binding(get: { vm.remoteListenerEnabled }, set: { vm.setRemoteListenerEnabled($0) }),
                                            status: vm.remoteListenerStatus, problem: vm.remoteListenerProblem,
                                            problemDetail: vm.remoteListenerProblemDetail),
                          notInFleet: vm.remoteHosts.notInFleet.map {
                              FleetNotInFleetMac(id: $0.id, name: $0.name, host: $0.host, port: $0.port)
                          },
                          dismissNotInFleet: { vm.remoteHosts.dismissNotInFleet(id: $0) },
                          code: FleetCodeSettings(
                              uncommitted: vm.settings.fleetUncommitted, setUncommitted: { vm.settings.fleetUncommitted = $0 },
                              spaces: vm.state.spaces.filter { !$0.hidden && $0.repoKey != nil }.map {
                                  FleetExcludeSpace(id: $0.id, name: $0.name, excludes: vm.settings.fleetExcludes(of: $0.id))
                              },
                              setExcludes: { vm.settings.setFleetExcludes($1, of: $0) }),
                          dispatch: FleetDispatchControls(
                              autoDispatch: Binding(get: { vm.settings.autoDispatch(pairedMacs: vm.fleetPage.snapshot.peers.count) },
                                                    set: { vm.settings.fleetAutoDispatch = $0 }),
                              threadsCanSend: Binding(get: { vm.settings.fleetThreadsCanSend }, set: { vm.settings.fleetThreadsCanSend = $0 }),
                              batteryCountsHalf: Binding(get: { vm.settings.fleetBatteryCountsHalf }, set: { vm.settings.fleetBatteryCountsHalf = $0 })))
                .task { await vm.refreshRemoteListener() }
        case .advanced: AdvancedSettings(vm: vm)
        case .experiments:
            ExperimentsSettings(model: vm.suggestions, instructions: vm.instructions, settings: vm.settings,
                                showsProjects: vm.legacyProjectsServed, orchestrators: vm.orchestratorsExperimentRow, page: Binding(get: { vm.experimentsPage }, set: { vm.experimentsPage = $0 })) { vm.settingsSection = .instructions }
        }
    }

    private var detail: some View {
        Group {
            // Spaces draws its own column, header and bar (the space pages), so it is never inside the shared scroll view.
            if vm.settingsSection == .projects {
                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    Group { page }
                        .shTransition(.content)
                        .frame(maxWidth: AppLayout.settingsColumnWidth, alignment: .leading)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("SettingsPageContent")
                        .padding(.top, AppLayout.settingsTop - (backTitle == nil ? 0 : AppLayout.settingsUpLinkLift))
                        .padding(.bottom, AppLayout.settingsBottom)
                        .padding(.horizontal, SH.Space.xxxl)
                        // The one column, centered; a page picked in the nav cross-fades in place and
                        // search switches pages at once.
                        .frame(maxWidth: .infinity)
                        .shAnimation(.content, value: vm.settingsSection)
                }
                .scrollContentBackground(.hidden)
                // The confirmation belongs to the viewport, not a row that can scroll away.
                .shToast(item: $toast, headerHeight: AppLayout.settingsTop + AppLayout.settingsGroupHeaderHeight)
                .overlay(alignment: .bottom) {
                    // The page fades into the modal's foot (the board's 32pt `gs-scroll` shade).
                    LinearGradient(colors: [Color.sh.bgWindow.opacity(0), Color.sh.bgWindow], startPoint: .top, endPoint: .bottom)
                        .frame(height: AppLayout.settingsFadeHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .shTransition(.content)
                .onPreferenceChange(SettingsScrollTargets.self) { laidOut in
                    MainActor.assumeIsolated { if laidOutTargets != laidOut { laidOutTargets = laidOut } }
                }
                // A link into another page's group (Sign-in's Add a provider): once the target is laid out, which
                // can be a while after its page appears (a slow Mac, a list read after the page opens).
                .task(id: SettingsScrollRequest(target: vm.settingsScrollTarget,
                                                laidOut: vm.settingsScrollTarget.map(laidOutTargets.contains) ?? false)) {
                    guard let target = vm.settingsScrollTarget, laidOutTargets.contains(target) else { return }
                    withSHAnimation(.scroll) { proxy.scrollTo(target, anchor: .top) }
                    vm.settingsScrollTarget = nil
                }
                }
            }
        }
        .onChange(of: vm.settingsSection) { toast = nil }
        .shAnimation(.content, value: vm.settingsSection == .projects && vm.projects.selected != nil)
        .background(Color.sh.bgWindow)
    }

    /// ✕ and a click on the scrim: out of Settings, through an unsaved profile's guard.
    static func close(_ vm: ShepherdViewModel) {
        guard vm.projectCookies.pending == nil, !vm.projectCookies.clearing else { return }
        let leave = { vm.showSettings = false }
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave(leave) } else { leave() }
    }
}

/// A link into another page's group: where it scrolls, and whether that is laid out yet.
private struct SettingsScrollRequest: Equatable {
    let target: String?
    let laidOut: Bool
}

/// The `settingsScrollTarget`s laid out on the page (`settingsScrollTarget(_:)`).
struct SettingsScrollTargets: PreferenceKey {
    static let defaultValue: Set<String> = []
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) { value.formUnion(nextValue()) }
}

extension View {
    /// A place a link into Settings scrolls to (`ShepherdViewModel.settingsScrollTarget`): its `id`, and word once
    /// it is laid out, so the scroll never runs before it has a place on the page.
    func settingsScrollTarget(_ id: String) -> some View { modifier(SettingsScrollTargetModifier(id: id)) }
}

private struct SettingsScrollTargetModifier: ViewModifier {
    let id: String
    @State private var laidOut = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { $0.size.height > 0 } action: { laidOut = $0 }
            // Added to what it holds: Extensions' rows are targets inside the Extensions target.
            .transformPreference(SettingsScrollTargets.self) { if laidOut { $0.insert(id) } }
            .id(id)
    }
}

/// Settings as a modal (SettingsModal).
struct SettingsOverlay: View {
    var vm: ShepherdViewModel

    var body: some View {
        SettingsModal(isPresented: vm.showSettings, closeLabel: "Close settings", close: { SettingsView.close(vm) }) {
            SettingsView(vm: vm)
        }
    }
}

/// The Settings modal's frame, for Settings and for a Project's settings: 980 × 680 at most, centered over the window on its
/// scrim, radius 12 with a `lineStrong` line and the popover's shadow, ✕ in its top-right corner. A click on the scrim or ✕
/// runs `close`.
struct SettingsModal<Content: View>: View {
    let isPresented: Bool
    let closeLabel: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if isPresented {
                    Color.sh.modalScrim
                        .contentShape(Rectangle())
                        .onTapGesture(perform: close)
                        .accessibilityHidden(true)
                        .shTransition(.content)
                    let shape = RoundedRectangle(cornerRadius: SH.Radius.l)
                    content()
                        .clipShape(shape)
                        .shBorder(Color.sh.lineSubtle, radius: SH.Radius.l)
                        .shFloatBackground(shape.fill(Color.sh.bgWindow))
                        .overlay(alignment: .topTrailing) {
                            Button(action: close) {
                                Image(systemName: "xmark")
                                    .font(.sh(.caption))
                                    .foregroundStyle(Color.sh.textSecondary)
                                    .frame(width: SH.Height.controlS, height: SH.Height.controlS)
                                    .background(Color.sh.bgHover, in: Circle())
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .shHelp("Close (Esc)")
                            .accessibilityLabel(closeLabel)
                            .padding(SH.Space.l)
                        }
                        .frame(width: min(AppLayout.settingsModalWidth, geo.size.width - 2 * AppLayout.settingsModalMargin),
                               height: min(AppLayout.settingsModalHeight, geo.size.height - 2 * AppLayout.settingsModalMargin))
                        // VoiceOver stays inside Settings while it is up.
                        .accessibilityAddTraits(.isModal)
                        .shTransition(.overlay, anchor: .center)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(isPresented)
        // However it opened or closed: ⌘,, the app menu, ✕, Esc, the palette.
        .shAnimation(.overlay, value: isPresented)
    }
}

/// A row found by the search, listed under its page: jumps to the page.
private struct SettingsSearchHitRow: View {
    let hit: SettingsSearchHit
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(hit.item)
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .padding(.leading, SHSettingsNavMetrics.rowPadding + SH.Space.m)
                .frame(maxWidth: .infinity, minHeight: SH.Height.controlS, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .accessibilityLabel("\(hit.item), in \(hit.section.title)")
    }
}

/// A row the search found: its page and its title, which together name it.
struct SettingsSearchHit: Identifiable, Hashable {
    let section: SettingsSection
    let item: String
    /// A row found by its own name (an MCP server), not a titled row: a server named like a toggle keeps its own hit.
    var isServer = false
    var id: String { "\(section.rawValue)/\(isServer ? "server/" : "")\(item)" }

    /// Where on its page the hit's row is, for a page long enough to need it (Pi); nil lands at the top.
    var scrollTarget: String? {
        guard section == .pi, !isServer else { return nil }
        if let row = SettingsCatalog.groups(on: .pi).flatMap({ $0.rows() }).first(where: { $0.title == item }) {
            switch row.group {
            case .slashCommands: return PiSettings.slashCommandsID
            case .context: return PiSettings.contextID
            case .subagents: return PiSettings.subagentsID
            default: return nil
            }
        }
        if let setting = HarnessSettings.settings(of: "pi").first(where: { $0.title == item }) {
            return HarnessOptionGroups.id("pi", setting.group)
        }
        switch item {
        case "Extensions": return ExtensionsSettingsGroup.scrollID
        case "APPEND_SYSTEM.md": return PiSettings.instructionsID
        case "Shepherd’s pi", "Models": return PiSettings.shepherdPiID
        default: return nil
        }
    }
}

/// The Mac's Settings pages. Their words, order and groups are `SettingsCatalog`'s; these are the values a window saves.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, appearance, keyboard
    case pi, kestrel, muse, claude, codex, antigravity, models, agents, instructions, skills, tools, hooks
    case projects, worktrees, apps, fleet
    case advanced, experiments
    case subagents, piSlashCommands

    init(_ page: SettingsCatalog.Page) {
        self = switch page {
        case .general: .general
        case .appearance: .appearance
        case .keyboard: .keyboard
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
        case .spaces: .projects
        case .git: .worktrees
        case .apps: .apps
        case .fleet: .fleet
        case .advanced: .advanced
        case .experiments: .experiments
        case .profiles: .subagents
        case .slashCommands: .piSlashCommands
        }
    }

    /// The nav's order, then the pages under another.
    static let allCases: [SettingsSection] = SettingsCatalog.Page.allCases.map(SettingsSection.init)

    var page: SettingsCatalog.Page {
        switch self {
        case .general: .general
        case .appearance: .appearance
        case .keyboard: .keyboard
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
        case .projects: .spaces
        case .worktrees: .git
        case .apps: .apps
        case .fleet: .fleet
        case .advanced: .advanced
        case .experiments: .experiments
        case .subagents: .profiles
        case .piSlashCommands: .slashCommands
        }
    }

    var id: String { rawValue }

    /// The nav's groups: a label for each run of pages, or none.
    static let groups: [(title: String?, sections: [SettingsSection])] =
        SettingsCatalog.pageGroups(on: .mac).map { ($0.title, $0.pages.map(SettingsSection.init)) }

    /// The page a sub-page opens from; nil for a page in the nav.
    var parent: SettingsSection? { page.parent.map(SettingsSection.init) }

    /// The nav row this page highlights.
    var navSelection: SettingsSection { parent ?? self }

    var title: String { page.title }

    /// Row titles on the page, as the search lists them under the section, but for the one of Projects and Orchestrators the
    /// host doesn't have.
    var items: [String] { entries().map(\.title) }

    private func entries(experiment: ExperimentsSwitchRow = .projects, shown: SettingsCatalog.Shown = .everything) -> [SettingsCatalog.Entry] {
        SettingsCatalog.entries(on: page, for: .mac, shown: shown).filter { entry in
            guard self == .experiments, [SettingsCatalog.projectsExperiment, SettingsCatalog.orchestratorsExperiment].contains(entry.title) else { return true }
            return entry.title == experiment.title
        }
    }

    /// Items matching `query` by title or keyword; every item when the section's name matches.
    /// `rows` are the page's own rows found by name (MCP servers' servers).
    /// `experiment` is the row this Mac's host has where Experiments lists Projects.
    /// `shown` leaves out the rows this Mac's switches keep off the page.
    func matches(for query: String, rows: [String] = [], experiment: ExperimentsSwitchRow = .projects,
                 shown: SettingsCatalog.Shown = .everything) -> [String] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let entries = entries(experiment: experiment, shown: shown)
        if title.localizedCaseInsensitiveContains(query) { return entries.map(\.title) }
        return entries.filter { $0.matches(query) }.map(\.title) + rows.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    /// Every hit for `query`, page by page in nav order; a hit is named by its page and title.
    /// `rows` are pages' own rows found by name (Tools' MCP servers).
    static func hits(for query: String, rows: [SettingsSection: [String]] = [:],
                     experiment: ExperimentsSwitchRow = .projects, shown: SettingsCatalog.Shown = .everything) -> [SettingsSearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return allCases.flatMap { section in
            section.matches(for: query, experiment: experiment, shown: shown).map { SettingsSearchHit(section: section, item: $0) }
                + (needle.isEmpty ? [] : (rows[section] ?? []).filter { $0.localizedCaseInsensitiveContains(needle) }
                    .map { SettingsSearchHit(section: section, item: $0, isServer: true) })
        }
    }

}
