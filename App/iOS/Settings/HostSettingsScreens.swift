import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

// A host's own settings on iPhone and iPad (home track): the sections of Settings ▸ Models, Agents,
// Tools, Git and Pi, drawn from `SettingsCatalog` as the Mac's are, as the host keeps them (`hostSettings.v1`). A change shows at once
// and goes to the host; one it refuses springs back with its reason.

/// The settings host's described rows (`SettingsCatalog`): the groups of Settings ▸ Models, Agents, Tools, Git and Pi, under
/// the line that says which Mac they change.
struct HostSettingsSections: View {
    let store: SettingsStore
    let groups: [SettingsCatalog.Group]
    var extensionsBelow = false
    /// The harness whose own cards sit among these (Pi's): Behavior first, Limits after Context.
    var harness: String?

    var body: some View {
        HostSettingsBody(store: store, groups: groups, extensionsBelow: extensionsBelow, harness: harness) { settings, host in
            HostSettingsGroups(store: store, groups: groups, settings: settings, host: host, harness: harness)
        }
    }
}

/// Each group as a section, in the catalog's order and words, with the rows the host has now.
private struct HostSettingsGroups: View {
    let store: SettingsStore
    let groups: [SettingsCatalog.Group]
    let settings: HostSettings
    let host: SettingsHost
    var harness: String?
    @State private var listing = ModelListing(models: [], defaultModel: nil)

    var body: some View {
        let shown = SettingsCatalog.Shown(settings, on: host)
        if let harness {
            HarnessOptionCards(store: store, harness: harness, groups: [.behavior], settings: settings, host: host)
        }
        ForEach(groups) { group in
            let rows = group.rows(shown)
            if !rows.isEmpty {
                SettingsSection(group.title) {
                    SHListCard {
                        ForEach(rows) { HostSettingRow(store: store, row: $0, settings: settings, host: host, listing: listing) }
                    }
                    .environment(\.retryModelListing, {
                        if let again = await ModelCatalog.retry(on: store.mobileHost(host.id)) { listing = again }
                    })
                    if let footnote = group.footnote { SettingsFootnote(footnote) }
                }
            }
            if group == .context, let harness {
                HarnessOptionCards(store: store, harness: harness, groups: [.limits], settings: settings, host: host)
            }
        }
        if groups.contains(where: { $0 == .newThreads || $0 == .subagents }) {
            ModelCatalogLoader(store: store, id: host.id, listing: $listing)
        }
    }
}

/// Pi's Slash commands card (Tools' on a host that predates `harnesses.v1`). Its page says which Mac they are on, and the
/// sections after it say why nothing shows while the host is away.
struct SlashCommandsLinkSection: View {
    let store: SettingsStore

    var body: some View {
        if let host = store.settingsHost, let settings = store.hostSettings.settings(of: host) {
            HostSettingsGroups(store: store, groups: [.slashCommands], settings: settings, host: host)
        }
    }
}

/// One described row with its control: a switch, a menu of its choices, a model, or the page it opens.
struct HostSettingRow: View {
    let store: SettingsStore
    let row: SettingsCatalog.Row
    let settings: HostSettings
    let host: SettingsHost
    var listing = ModelListing(models: [], defaultModel: nil)
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        switch row {
        case .model:
            model(settings.defaultModel) { .defaultModel($0) }
        case .thinking:
            choice(settings.defaultThinking, SettingsCatalog.thinkingChoices) { .defaultThinking($0) }
        case .speed:
            choice(settings.defaultServiceTier, SettingsCatalog.speedChoices) { .defaultServiceTier($0) }
        case .shortText:
            model(settings.textGenerationModel, job: .shortText, explicitPi: host.serves(RemoteProtocol.harnessesCapability)) { .textGenerationModel($0) }
        case .suggestedPrompts:
            toggle(settings.promptSuggestions) { .promptSuggestions($0) }
        case .imageDescriptions:
            model(settings.visionModel, imagesOnly: true, job: .imageReading, explicitPi: host.serves(RemoteProtocol.harnessesCapability)) { .visionModel($0) }
        case .sendQueued:
            choice(settings.queueDelivery, SettingsCatalog.queueChoices) { .queueDelivery($0) }
        case .threadsStartThreads:
            toggle(settings.threadsStartThreads) { .threadsStartThreads($0) }
        case .threadPlace:
            choice(settings.subThreadPlace, SettingsCatalog.threadPlaceChoices) { .subThreadPlace($0) }
        case .profiles:
            SubagentProfilesRow(store: store, host: host)
        case .repoMCP:
            toggle(settings.mcpProjectConfig) { .mcpProjectConfig($0) }
        case .computerUse:
            toggle(settings.computerUseEnabled) { .computerUseEnabled($0) }
        case .worktreeStorage:
            drill(note: row.hint, value: "Review", to: .worktreeStorage)
        case .branchFrom:
            choice(settings.worktreeBase, SettingsCatalog.branchChoices) { .worktreeBase($0) }
        case .fetchFirst:
            toggle(settings.fetchBeforeCreating) { .fetchBeforeCreating($0) }
        case .draftCommits:
            toggle(settings.generatePRDescriptions) { .generatePRDescriptions($0) }
        case .closeOnMerge:
            toggle(settings.closeOnMerge) { .closeOnMerge($0) }
        case .worktreeDelete:
            choice(settings.worktreeDeleteAction, SettingsCatalog.worktreeDeleteChoices) { .worktreeDeleteAction($0) }
        case .commands:
            let off = settings.slashCommands.filter { settings.hiddenSlashCommands.contains($0.name) }.count
            drill(note: settings.slashCommands.isEmpty ? "None listed yet" : "\(settings.slashCommands.count - off) on, \(off) off",
                  value: "Manage", to: .slashCommands)
        case .compactAt:
            choice(settings.compactAtPercent, SettingsCatalog.compactAtChoices) { .compactAtPercent($0) }
        case .terminals, .review, .browser, .designReferences, .subscriptionUsage, .trimToolOutput, .deferTools, .codemode, .deferMCP,
             .nativeSubagents, .showSubagents:
            if let bundled = settings.bundledExtensions.first(where: { $0.id == row.bundled }) {
                toggle(bundled.on) { .bundledExtension(id: bundled.id, on: $0) }
            }
        case .subagentModel:
            model(settings.subagentDefaults.model, forHelpers: true) { subagents(\.model, $0) }
        case .subagentThinking:
            choice(settings.subagentDefaults.thinking, SettingsCatalog.subagentThinkingChoices) { subagents(\.thinking, $0) }
        case .subagentContext:
            choice(settings.subagentDefaults.context, SettingsCatalog.subagentContextChoices) { subagents(\.context, $0) }
        }
    }

    private func post(_ change: HostSettingChange) { store.hostSettings.post(change, on: host) }

    private func toggle(_ on: Bool, change: @escaping (Bool) -> HostSettingChange) -> some View {
        SettingsControlRow(row.title, note: row.hint) {
            Toggle(row.label, isOn: Binding(get: { on }, set: { post(change($0)) }))
                .toggleStyle(.shTouchSwitch)
                .labelsHidden()
        }
    }

    private func choice<Value: Hashable>(_ value: Value, _ choices: [(Value, String)], change: @escaping (Value) -> HostSettingChange) -> some View {
        SettingsControlRow(row.title, note: row.hint) {
            SettingsPicker(row.label, selection: value, options: choices.map(\.0),
                           title: { value in choices.first { $0.0 == value }?.1 ?? "" }) { post(change($0)) }
        }
    }

    private func model(_ value: String?, imagesOnly: Bool = false, job: HarnessJob? = nil, forHelpers: Bool = false, explicitPi: Bool = false,
                       change: @escaping (String?) -> HostSettingChange) -> some View {
        SettingsControlRow(row.title, note: row.hint, wrappingValue: true) {
            HarnessModelField(title: row.label, selection: Binding(get: { value ?? "" }, set: { post(change($0.isEmpty ? nil : $0)) }),
                              resetTitle: row.unsetTitle, listing: listing, imagesOnly: imagesOnly, job: job, explicitPi: explicitPi, forHelpers: forHelpers, hostID: host.id)
        }
    }

    private func drill(note: String?, value: String, to route: SettingsRoute) -> some View {
        Button { navigator.open(.settings(route)) } label: { SettingsNavRow(row.title, note: note, value: value) }
            .buttonStyle(.shRow(radius: 0))
    }

    private func subagents<Value>(_ keyPath: WritableKeyPath<HostSettings.SubagentDefaults, Value>, _ value: Value) -> HostSettingChange {
        var next = settings.subagentDefaults
        next[keyPath: keyPath] = value
        return .subagentDefaults(next)
    }
}

private struct ModelCatalogLoader: View {
    let store: SettingsStore
    let id: UUID
    @Binding var listing: ModelListing

    var body: some View {
        let host = store.mobileHost(id)
        Color.clear.frame(height: 0)
            .task(id: host?.modelCatalogID) {
                let known = ComposerStates.shared.known[id]
                if let known { listing = known }
                let loaded = await ModelCatalog.listing(of: host)
                guard !Task.isCancelled else { return }
                listing = loaded ?? known ?? ModelListing(models: [], defaultModel: nil)
            }
            .id(id)
    }
}

/// The host's model catalog, asked once per connection.
enum ModelCatalog {
    static func listing(of host: MobileHost?) async -> ModelListing? {
        guard let host else { return nil }
        return await ComposerStates.shared.listing(for: host)
    }

    /// Try again: the host asks the harnesses it couldn't read again.
    static func retry(on host: MobileHost?) async -> ModelListing? {
        guard let host else { return nil }
        return await ComposerStates.shared.retryListing(for: host)
    }

    /// The catalog, with the current model kept even when the catalog lacks it.
    static func options(_ models: [String], current: String?) -> [String] {
        guard let current, !current.isEmpty, !models.contains(current) else { return models }
        return [current] + models
    }
}

/// Settings ▸ Git ▸ Worktree storage: the settings host's own folders.
struct WorktreeStorageScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold(SettingsCatalog.Row.worktreeStorage.title, store: store) {
            HostSettingsBody(store: store) { _, host in
                if store.hosts.count > 1 { SettingsLead("Worktrees on \(host.name).") }
                WorktreeStorageList(client: host.client, spacing: SH.Space.l) { repository, rows in
                    SettingsSection(repository) { SHListCard { rows } }
                }
                .id(host.id)
            }
        }
    }
}

/// Settings ▸ Git: how a host creates worktrees, and what happens when a thread's work is done.
struct WorktreesScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold(SettingsPage.git.title, store: store) {
            HostSettingsSections(store: store, groups: SettingsCatalog.groups(on: .git))
        }
    }
}

/// Settings ▸ Tools' foot on a host that predates `harnesses.v1`: the pi packages its pi loads itself, and how it updates.
struct InstalledExtensionSections: View {
    let store: SettingsStore

    var body: some View {
        if let host = store.settingsHost, let settings = store.hostSettings.settings(of: host) {
            SettingsSection("Installed on \(host.name)") {
                if settings.installedExtensions.isEmpty {
                    SettingsFootnote("No extensions installed on \(host.name).")
                } else {
                    SHListCard {
                        ForEach(settings.installedExtensions, id: \.self) { source in
                            Text(source)
                                .font(.sh(.mono))
                                .foregroundStyle(Color.sh.textPrimary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .padding(.horizontal, SH.Space.l)
                                .frame(maxWidth: .infinity, minHeight: SHListMetrics.rowHeight, alignment: .leading)
                        }
                    }
                }
            }
            SettingsSection("Updates") {
                SettingsFootnote(["The agent engine and bundled extensions update with Shepherd on the host.", HostSettingsPresentation.agentVersion(settings).map { "\(host.name) runs \($0)." }]
                    .compactMap { $0 }.joined(separator: " "))
            }
        }
    }
}

/// Pi ▸ Subscriptions' last row: Shepherd's Anthropic and Codex usage beside each plan.
struct PiUsageRow: View {
    let store: SettingsStore

    var body: some View {
        if let host = store.settingsHost, let settings = store.hostSettings.settings(of: host) {
            HostSettingRow(store: store, row: .subscriptionUsage, settings: settings, host: host)
        }
    }
}

/// Settings ▸ Pi ▸ Slash commands (Tools on a host that predates `harnesses.v1`): every command the host's pi listed, each with a switch.
struct SlashCommandsScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold(SettingsCatalog.Page.slashCommands.title, store: store) {
            HostSettingsBody(store: store, groups: [.slashCommands]) { settings, host in
                SlashCommandsSection(commands: settings.slashCommands, hidden: Set(settings.hiddenSlashCommands)) { name, on in
                    store.hostSettings.post(.slashCommand(name: name, on: on), on: host)
                }
            }
        }
    }
}

/// Skills ▸ Options: whether the composer's / menu lists every skill.
struct SkillsSlashMenuSection: View {
    let store: SettingsStore

    var body: some View {
        HostSettingsBody(store: store) { settings, host in
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SettingsSection("Options") {
                    SHListCard {
                        SettingsSwitchRow("Skills in the / menu", note: "List every skill as /skill:name in the composer’s slash menu.",
                                          isOn: settings.skillsInSlashMenu) { store.hostSettings.post(.skillsInSlashMenu($0), on: host) }
                    }
                }
            }
        }
    }
}

/// Settings ▸ Slash commands on a host: every command its pi listed, each with a switch.
private struct SlashCommandsSection: View {
    let commands: [NativeCommand]
    let hidden: Set<String>
    let toggle: (String, Bool) -> Void

    var body: some View {
        SettingsSection(SettingsCatalog.Page.slashCommands.title) {
            if commands.isEmpty {
                SHListCard { SettingsRow(SettingsCatalog.noCommands, subtitle: SettingsCatalog.noCommandsHint, subtitleMono: false, chevron: false, wrapsText: true) }
            } else {
                SHListCard {
                    ForEach(commands, id: \.name) { command in
                        SettingsSwitchRow("/" + command.name, note: command.description, isOn: !hidden.contains(command.name)) {
                            toggle(command.name, $0)
                        }
                    }
                }
                SettingsFootnote(SettingsCatalog.commandsFootnote)
            }
        }
    }
}

// MARK: The page

/// A Settings page of stacked sections (MobileSettingsGeneral, MobileExperiments, MobileHooks): on the phone its
/// 28pt title over its lead; beside the iPad's list a bar with its title, subtitle and actions. Pulling it reads
/// every host again. Host pages put their bodies in it, so one page can hold sections of several host models
/// (Models, Tools).
struct SettingsPageScaffold<Content: View, Actions: View>: View {
    let title: String
    let subtitle: String?
    let lead: String?
    let store: SettingsStore?
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content
    @Environment(\.settingsColumn) private var inColumn

    init(_ title: String, subtitle: String? = nil, lead: String? = nil, store: SettingsStore? = nil,
         @ViewBuilder actions: @escaping () -> Actions, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.lead = lead
        self.store = store
        self.actions = actions
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            if inColumn { PadColumnBar(title: title, subtitle: subtitle, inset: MobileLayout.settingsPadPageInset, actions: actions) }
            ScrollView {
                VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                    if !inColumn { SettingsHeading(title) }
                    if let lead { SettingsLead(lead).padding(.top, inColumn ? 0 : -MobileLayout.settingsLeadPull) }
                    content()
                }
                .padding(.horizontal, inColumn ? MobileLayout.settingsPadPageInset : MobileLayout.gutter)
                .padding(.bottom, MobileLayout.sectionSpacing)
                .frame(maxWidth: MobileLayout.homeMaxWidth)
                .frame(maxWidth: .infinity)
            }
            .modifier(SettingsRefresh(action: store.map { store in { await store.refresh() } }))
        }
        .background(Color.sh.bgWindow)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .task { if !inColumn { await store?.watch() } }
    }
}

/// Pull to read again, where a page has something to read.
private struct SettingsRefresh: ViewModifier {
    let action: (() async -> Void)?

    func body(content: Content) -> some View {
        if let action { content.refreshable { await action() } } else { content }
    }
}

extension SettingsPageScaffold where Actions == EmptyView {
    init(_ title: String, subtitle: String? = nil, lead: String? = nil, store: SettingsStore? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title, subtitle: subtitle, lead: lead, store: store, actions: { EmptyView() }, content: content)
    }
}

/// A host's settings as sections: which Mac the described `groups` change when there are several, then the host's settings
/// once read, or why they can't be shown.
struct HostSettingsBody<Content: View>: View {
    let store: SettingsStore
    var groups: [SettingsCatalog.Group] = []
    /// The page draws the host's extensions under these.
    var extensionsBelow = false
    /// The harness whose own cards the content draws.
    var harness: String?
    @ViewBuilder let content: (HostSettings, SettingsHost) -> Content

    var body: some View {
        let host = store.settingsHost
        VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
            if let problem = store.hostSettings.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { store.hostSettings.dismissProblem() }.buttonStyle(.shTouchPill)
                }
            }
            if let host {
                switch store.hostSettings.state(of: host) {
                case .loaded(let settings):
                    if store.hosts.count > 1,
                       let line = SettingsCatalog.reachLine(groups, shown: SettingsCatalog.Shown(settings, on: host),
                                                            extensions: extensionsBelow && store.hostConfig.servesExtensions(host), host: host.name,
                                                            sharing: store.fleet.sharing[host.id],
                                                            options: harness.map { HarnessOptionCards.rows(of: $0, on: host) } ?? []) {
                        SettingsLead(line)
                    }
                    content(settings, host)
                case .loading:
                    SHBusyLabel("Reading the settings…")
                        .frame(maxWidth: .infinity)
                case .offline:
                    SettingsFootnote("\(host.name) is offline.")
                case .unsupported:
                    SettingsFootnote("Update Shepherd on \(host.name) to change its settings.")
                case .failed(let reason):
                    SettingsFootnote(reason, tone: .failed)
                }
            } else {
                SettingsFootnote("Add a host in Settings ▸ Fleet to change its settings here.")
            }
        }
        .shAnimation(.content, value: host.map { store.hostSettings.state(of: $0) })
        .task(id: SharingRead(host: host?.id, refreshes: store.refreshes)) {
            if !groups.isEmpty || harness != nil, store.hosts.count > 1, let host { await store.fleet.readSharing(host) }
        }
    }

    /// Whether the host shares its settings is read again with the page.
    private struct SharingRead: Equatable {
        var host: UUID?
        var refreshes: Int
    }
}

// MARK: Rows

/// A row of a Settings card with a control (the boards' `gt-r`): its title over an optional note (`code`
/// and **names** marked as the Mac's Settings mark them), the control trailing.
struct SettingsControlRow<Control: View>: View {
    let title: String
    let note: String?
    /// The control is a value that wraps: it takes its one-line width out of what the title leaves.
    let wrappingValue: Bool
    @ViewBuilder let control: () -> Control

    init(_ title: String, note: String? = nil, wrappingValue: Bool = false, @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.note = note
        self.wrappingValue = wrappingValue
        self.control = control
    }

    var body: some View {
        let layout = wrappingValue ? AnyLayout(SettingsValueLayout()) : AnyLayout(HStackLayout(spacing: SH.Space.l))
        layout {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(title)
                    .font(.sh(.ui))
                    .foregroundStyle(Color.sh.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note {
                    SHMarkupText(note, size: MobileLayout.settingsNoteSize, codeSize: MobileLayout.settingsNoteCodeSize)
                        .foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if wrappingValue {
                // One subview for the layout, whatever the control builds.
                HStack(spacing: SH.Space.l) { control() }
            } else {
                control()
            }
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
    }
}

/// A title, then a value at the trailing edge. The value has its one-line width while the title's own leaves room for it,
/// and wraps beyond that; a long title and a long value share the row evenly.
private struct SettingsValueLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = widths(proposal.width, subviews)
        let title = subviews[0].sizeThatFits(ProposedViewSize(width: widths.title, height: nil))
        let value = subviews[1].sizeThatFits(ProposedViewSize(width: widths.value, height: nil))
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? title.width + SH.Space.l + value.width
        return CGSize(width: width, height: max(title.height, value.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = widths(bounds.width, subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: widths.title, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(width: widths.value, height: nil))
    }

    private func widths(_ width: CGFloat?, _ subviews: Subviews) -> (title: CGFloat?, value: CGFloat?) {
        guard let width, width.isFinite else { return (nil, nil) }
        let room = max(width - SH.Space.l, 0)
        let left = room - subviews[0].sizeThatFits(.unspecified).width
        let value = min(subviews[1].sizeThatFits(.unspecified).width, max(left, room / 2))
        return (room - value, value)
    }
}

/// A row with a switch.
struct SettingsSwitchRow: View {
    let title: String
    let note: String?
    let isOn: Bool
    let toggle: (Bool) -> Void

    init(_ title: String, note: String? = nil, isOn: Bool, toggle: @escaping (Bool) -> Void) {
        self.title = title
        self.note = note
        self.isOn = isOn
        self.toggle = toggle
    }

    var body: some View {
        SettingsControlRow(title, note: note) {
            Toggle(title, isOn: Binding(get: { isOn }, set: toggle))
                .toggleStyle(.shTouchSwitch)
                .labelsHidden()
        }
    }
}

/// A choice among a few options, as a menu showing the current one.
struct SettingsPicker<Option: Hashable>: View {
    let label: String
    let selection: Option
    let options: [Option]
    let title: (Option) -> String
    let choose: (Option) -> Void
    /// The value wraps rather than losing its middle, in a row whose `wrappingValue` gives it the room.
    let wraps: Bool

    init(_ label: String, selection: Option, options: [Option], title: @escaping (Option) -> String, wraps: Bool = false,
         choose: @escaping (Option) -> Void) {
        self.wraps = wraps
        self.label = label
        self.selection = selection
        self.options = options
        self.title = title
        self.choose = choose
    }

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button { choose(option) } label: {
                    if option == selection { Label(title(option), systemImage: "checkmark") } else { Text(title(option)) }
                }
            }
        } label: {
            SettingsMenuLabel(title(selection), wraps: wraps)
        }
        .accessibilityLabel(label)
        .accessibilityValue(title(selection))
    }
}

/// A menu's current value with its up-down chevrons.
struct SettingsMenuLabel: View {
    let text: String
    let mono: Bool

    private let wraps: Bool

    init(_ text: String, mono: Bool = false, wraps: Bool = false) {
        self.wraps = wraps
        self.text = text
        self.mono = mono
    }

    var body: some View {
        HStack(spacing: SH.Space.xs) {
            Text(text)
                .font(mono ? .shMono(MobileLayout.settingsNoteSize) : .shSans(MobileLayout.settingsNoteSize))
                .foregroundStyle(Color.sh.textSecondary)
                .lineLimit(wraps ? nil : 1)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: wraps)
                .truncationMode(.middle)
            Image(systemName: SHGlyph.popupChevrons.symbolName)
                .font(.shSans(MobileLayout.settingsChevronSize, .medium))
                .foregroundStyle(Color.sh.textTertiary)
        }
        // The cap is where a value truncates; a wrapping one takes what its row leaves it.
        .frame(maxWidth: wraps ? nil : MobileLayout.settingsMenuMaxWidth, alignment: .trailing)
        .contentShape(Rectangle())
    }
}

/// A page's problem: one that stands until it is fixed, else the last action's, dismissed with OK.
struct SettingsProblemBanner: View {
    let standing: String?
    let problem: String?
    let dismiss: () -> Void

    var body: some View {
        if let standing {
            SHBanner(.failed, title: standing)
        } else if let problem {
            SHBanner(.failed, title: problem) {
                Button("OK", action: dismiss).buttonStyle(.shTouchPill)
            }
        }
    }
}

/// A line under a card, or in place of one: `textTertiary`, `failed` for a problem.
struct SettingsFootnote: View {
    let text: String
    let tone: Tone

    enum Tone { case quiet, failed }

    init(_ text: String, tone: Tone = .quiet) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text)
            .font(.shSans(MobileLayout.settingsCaptionSize))
            .foregroundStyle(tone == .failed ? Color.sh.failed : Color.sh.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SH.Space.xs)
    }
}
