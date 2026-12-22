import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// A host's own settings on iPhone and iPad (home track): the sections of Settings ▸ Models, Agents,
// Tools and Git, as the Mac groups them, as the host keeps them (`hostSettings.v1`). A change shows at once and goes to the host; one it refuses springs back
// with its reason. With several hosts, the page says which one it changes.

/// Settings ▸ Models, after Sign-in: what a host's new threads start with, and the models for its
/// small jobs.
struct ModelDefaultsSections: View {
    let store: SettingsStore
    @State private var listing = ModelListing(models: [], defaultModel: nil)

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            let agentDefaults = host.serves(RemoteProtocol.hostSettingsAgentDefaultsCapability)
            SettingsSection("Defaults for new threads") {
                SettingsCard {
                    SettingsControlRow("Model", wrappingValue: true) {
                        HarnessModelField(title: "Default model", selection: Binding(
                            get: { settings.defaultModel ?? "" },
                            set: { store.hostSettings.post(.defaultModel($0.isEmpty ? nil : $0), on: host) }),
                            resetTitle: "Use the agent’s default", listing: listing, hostID: host.id)
                    }
                    SettingsControlRow("Thinking") {
                        SettingsPicker("Thinking", selection: settings.defaultThinking, options: ThinkingLevel.allCases,
                                       title: HostSettingsPresentation.title) { store.hostSettings.post(.defaultThinking($0), on: host) }
                    }
                    if agentDefaults {
                        SettingsControlRow("Speed") {
                            SettingsPicker("Speed", selection: settings.defaultServiceTier, options: ServiceTier.allCases,
                                           title: { $0.title }) { store.hostSettings.post(.defaultServiceTier($0), on: host) }
                        }
                    }
                }
            }
            if host.serves(RemoteProtocol.hostSettingsTextGenerationModelCapability) || host.serves(RemoteProtocol.hostSettingsVisionModelCapability) {
                SettingsSection("Small jobs") {
                    SettingsCard {
                        if host.serves(RemoteProtocol.hostSettingsTextGenerationModelCapability) {
                            SettingsControlRow("Short text", note: "Titles, commit messages and suggested prompts", wrappingValue: true) {
                                HarnessModelField(title: "Text generation model", selection: Binding(
                                    get: { settings.textGenerationModel ?? "" },
                                    set: { store.hostSettings.post(.textGenerationModel($0.isEmpty ? nil : $0), on: host) }),
                                    resetTitle: "Automatic", listing: listing, explicitPi: host.serves(RemoteProtocol.harnessesCapability), hostID: host.id)
                            }
                        }
                        if host.serves(RemoteProtocol.hostSettingsPromptSuggestionsCapability) {
                            SettingsSwitchRow("Suggested prompts", note: "Shows a next prompt in the empty composer when a turn ends",
                                              isOn: settings.promptSuggestions) { store.hostSettings.post(.promptSuggestions($0), on: host) }
                        }
                        if host.serves(RemoteProtocol.hostSettingsVisionModelCapability) {
                            SettingsControlRow("Image descriptions", wrappingValue: true) {
                                HarnessModelField(title: "Image reading model", selection: Binding(
                                    get: { settings.visionModel ?? "" },
                                    set: { store.hostSettings.post(.visionModel($0.isEmpty ? nil : $0), on: host) }),
                                    resetTitle: "Automatic", listing: listing, imagesOnly: true, explicitPi: host.serves(RemoteProtocol.harnessesCapability), hostID: host.id)
                            }
                        }
                    }
                }
            }
            ModelCatalogLoader(store: store, id: host.id, listing: $listing)
        }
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
                let loaded = await ModelCatalog.listing(of: host)
                guard !Task.isCancelled else { return }
                listing = loaded ?? ModelListing(models: [], defaultModel: nil)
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

    /// The catalog, with the current model kept even when the catalog lacks it.
    static func options(_ models: [String], current: String?) -> [String] {
        guard let current, !current.isEmpty, !models.contains(current) else { return models }
        return [current] + models
    }
}

/// Settings ▸ Agents on a host that predates `harnesses.v1`: the queue, the threads a thread starts, context, and subagents
/// (Profiles opens its own page). A host with harnesses splits them between Agents and Pi.
struct AgentSettingsSections: View {
    let store: SettingsStore
    @State private var listing = ModelListing(models: [], defaultModel: nil)

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            let agentDefaults = host.serves(RemoteProtocol.hostSettingsAgentDefaultsCapability)
            QueueAndThreadSections(store: store, settings: settings, host: host)
            if agentDefaults {
                SettingsSection("Context") {
                    SettingsCard {
                        SettingsControlRow("Compact at", note: "Summarize context at this share of the model’s window. The default leaves 16k tokens free.") {
                            SettingsPicker("Compact at", selection: settings.compactAtPercent, options: [Int?.none] + HostSettings.compactAtChoices.map { Int?($0) },
                                           title: { $0.map { "\($0)%" } ?? "Agent’s default" }) { store.hostSettings.post(.compactAtPercent($0), on: host) }
                        }
                        ForEach(settings.bundledExtensions.filter { Self.contextSwitches.contains($0.id) }) { bundled in
                            SettingsSwitchRow(bundled.name, note: HostSettingsPresentation.note(forBundled: bundled.id), isOn: bundled.on) {
                                store.hostSettings.post(.bundledExtension(id: bundled.id, on: $0), on: host)
                            }
                        }
                    }
                    SettingsFootnote("Applies on next launch.")
                }
            }
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SubagentDefaultsSection(store: store, host: host, defaults: settings.subagentDefaults, listing: listing, hostID: host.id) {
                    store.hostSettings.post(.subagentDefaults($0), on: host)
                }
            }
            ModelCatalogLoader(store: store, id: host.id, listing: $listing)
        }
    }

    /// The Mac's Settings ▸ Agents ▸ Context switches, which the host lists with its bundled
    /// extensions; shown here, under Compact at, rather than with Tools' built-in ones.
    static let contextSwitches: Set<String> = ["context", "deferTools", "codemode"]
}

struct WorktreeStorageScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Worktree storage", store: store) {
            HostSettingsBody(store: store, explanation: nil) { _, host in
                MobileWorktreeStorage(client: host.client).id(host.id)
            }
        }
    }
}

private struct MobileWorktreeStorage: View {
    let client: (any SettingsClient)?
    @State private var storage = ClientWorktreeStorage()

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            HStack {
                Text(storage.summary).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                Spacer()
                Button("Rescan") { Task { await storage.load(client) } }.disabled(storage.busy)
            }
            ForEach(storage.groups) { group in
                SettingsSection(group.id) {
                    SettingsCard {
                        ForEach(group.rows) { row in
                            VStack(alignment: .leading, spacing: SH.Space.xs) {
                                HStack {
                                    Text(row.branch).font(.sh(.headline))
                                    Spacer()
                                    Text(ClientWorktreeStorage.size(row.bytes))
                                }
                                Text(row.ownership)
                                Text(row.status)
                                Text(row.path).font(.sh(.caption)).textSelection(.enabled)
                                ForEach(row.actions) { action in
                                    Button(action.output.map { "Review \($0) (\(ClientWorktreeStorage.size(action.bytes)))…" } ?? "Review removal…") {
                                        storage.select(action, in: row)
                                    }
                                }
                            }
                            .font(.sh(.ui))
                            .padding(SH.Space.l)
                        }
                    }
                }
            }
            Text("Shared disk blocks can make actual savings smaller. Branches stay in Git.")
                .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
        }
        .task { await storage.load(client) }
        .alert(item: $storage.review) { review in
            Alert(title: Text(review.title), message: Text(review.message),
                  primaryButton: .destructive(Text(review.action.output == nil ? "Remove checkout" : "Move to Trash")) {
                      Task { await storage.load(client, confirmation: review.id) }
                  }, secondaryButton: .cancel())
        }
    }
}

/// Settings ▸ Git: how a host creates worktrees, and what happens when a thread's work is done.
struct WorktreesScreen: View {
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Git", store: store) {
            HostSettingsBody(store: store, explanation: nil) { settings, host in
            let post: (HostSettingChange) -> Void = { store.hostSettings.post($0, on: host) }
            SettingsCard {
                Button { navigator.open(.settings(.worktreeStorage)) } label: {
                    SettingsNavRow("Worktree storage", note: "Disk usage and cleanup", value: "Review")
                }
                .buttonStyle(.shRow(radius: 0))
            }
            SettingsSection("New worktrees") {
                SettingsCard {
                    SettingsControlRow("Base branch",
                                       note: "**Remote default** starts clean from origin's default branch. **Current branch** stacks on the checkout's work in progress.") {
                        SettingsPicker("Base branch", selection: settings.worktreeBase, options: HostSettings.WorktreeBase.allCases,
                                       title: HostSettingsPresentation.title) { post(.worktreeBase($0)) }
                    }
                    SettingsSwitchRow("Fetch first",
                                      isOn: settings.fetchBeforeCreating) { post(.fetchBeforeCreating($0)) }
                }
            }
            SettingsSection("Commits") {
                SettingsCard {
                    SettingsSwitchRow("Draft commit messages", note: "When off, use the file list.",
                                      isOn: settings.generatePRDescriptions) { post(.generatePRDescriptions($0)) }
                }
            }
            let closeOnMerge = host.serves(RemoteProtocol.hostSettingsCloseOnMergeCapability)
            if host.serves(RemoteProtocol.hostSettingsV2Capability) || closeOnMerge {
                SettingsSection("Deleting") {
                    SettingsCard {
                        if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                            SettingsControlRow("Worktree", note: "Remove still warns about unsaved work.") {
                                SettingsPicker("Worktree", selection: settings.worktreeDeleteAction,
                                               options: HostSettings.WorktreeDeleteAction.allCases,
                                               title: HostSettingsPresentation.title) { post(.worktreeDeleteAction($0)) }
                            }
                        }
                        if closeOnMerge {
                            SettingsSwitchRow("Close threads when their pull request merges",
                                              note: "Deletes the thread, its worktree and its branch, here and on GitHub. A thread that is running, asking, or holds uncommitted or unpushed work stays open with a note.",
                                              isOn: settings.closeOnMerge) { post(.closeOnMerge($0)) }
                        }
                    }
                }
            }
            }
        }
    }
}

/// Settings ▸ Tools, after MCP, on a host that predates `harnesses.v1`: the extensions Shepherd bundles into pi on a host,
/// its slash commands, and the ones its pi loads itself. The engine updates with Shepherd.
struct ExtensionSections: View {
    let store: SettingsStore

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            let post: (HostSettingChange) -> Void = { store.hostSettings.post($0, on: host) }
            SettingsSection("Built in") {
                SettingsCard {
                    // The Context switches live on Agents where the host serves them there.
                    ForEach(settings.bundledExtensions.filter { !host.serves(RemoteProtocol.hostSettingsAgentDefaultsCapability) || !AgentSettingsSections.contextSwitches.contains($0.id) }) { bundled in
                        SettingsSwitchRow(bundled.name, note: HostSettingsPresentation.note(forBundled: bundled.id), isOn: bundled.on) {
                            post(.bundledExtension(id: bundled.id, on: $0))
                        }
                    }
                }
                SettingsFootnote("Applies on next launch. Status and session tracking are always on.")
            }
            PiExtensionSections(store: store)
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SettingsSection("Configuration") {
                    SettingsCard {
                        SettingsSwitchRow("Also use a repo’s .mcp.json", note: "When off, all repos use only the host’s servers.",
                                          isOn: settings.mcpProjectConfig) { post(.mcpProjectConfig($0)) }
                    }
                }
                SettingsSection("Slash commands") {
                    SettingsCard { SlashCommandsLink(commands: settings.slashCommands, hidden: Set(settings.hiddenSlashCommands)) }
                }
            }
            SettingsSection("Installed on \(host.name)") {
                if settings.installedExtensions.isEmpty {
                    SettingsFootnote("No extensions installed on \(host.name).")
                } else {
                    SettingsCard {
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

/// Settings ▸ Agents ▸ Subagents on a host that predates `harnesses.v1`: what a subagent starts with unless its profile says.
/// On a host with harnesses it is Settings ▸ Pi ▸ Subagents (`PiSubagentSections`), and Profiles stays on Agents.
private struct SubagentDefaultsSection: View {
    let store: SettingsStore
    let host: SettingsHost
    let defaults: HostSettings.SubagentDefaults
    let listing: ModelListing
    let hostID: UUID
    let change: (HostSettings.SubagentDefaults) -> Void

    var body: some View {
        SettingsSection("Subagents") {
            SettingsCard {
                SubagentDefaultRows(defaults: defaults, listing: listing, hostID: hostID, change: change)
                SubagentProfilesRow(store: store, host: host)
            }
            SettingsFootnote("Profile settings override these defaults for new subagents.")
        }
    }
}

/// The defaults a subagent starts with: how many run, its model, thinking and context.
struct SubagentDefaultRows: View {
    let defaults: HostSettings.SubagentDefaults
    let listing: ModelListing
    let hostID: UUID
    var piTitles = false
    let change: (HostSettings.SubagentDefaults) -> Void

    var body: some View {
        SettingsControlRow(piTitles ? "Run at most" : "Concurrency", note: piTitles ? "Per parent, workflows included" : "How many subagents run at once.") {
            SettingsPicker("Concurrency", selection: defaults.concurrency, options: Array(HostSettings.SubagentDefaults.concurrencyRange),
                           title: { String($0) }) { set(\.concurrency, $0) }
        }
        SettingsControlRow("Model", wrappingValue: true) {
            HarnessModelField(title: "Subagent model", selection: Binding(
                get: { defaults.model ?? "" }, set: { set(\.model, $0.isEmpty ? nil : $0) }),
                resetTitle: "Inherit parent", listing: listing, hostID: hostID)
        }
        SettingsControlRow("Thinking") {
            SettingsPicker("Subagent thinking", selection: defaults.thinking, options: [ThinkingLevel?.none] + ThinkingLevel.allCases.map { $0 },
                           title: { $0?.title ?? "Inherit parent" }) { set(\.thinking, $0) }
        }
        SettingsControlRow("Context", note: piTitles ? nil : "**Fresh** starts empty; **Fork** starts from the parent's conversation.") {
            SettingsPicker("Subagent context", selection: defaults.context, options: HostSettings.SubagentDefaults.Context.allCases,
                           title: { $0 == .fork ? "Fork" : "Fresh" }) { set(\.context, $0) }
        }
    }

    private func set<Value>(_ keyPath: WritableKeyPath<HostSettings.SubagentDefaults, Value>, _ value: Value) {
        var next = defaults
        next[keyPath: keyPath] = value
        change(next)
    }
}

// MARK: Harnesses: Shepherd's settings and pi's apart

/// What the harness layout (SplitTools, SplitPhonePi) calls a host's bundled switches, by id, whatever name the host sends.
enum BundledSwitch {
    /// Tools ▸ Shepherd tools: every harness gets them.
    static let shepherdTools = ["panes", "review", "browser", "designReferences"]
    /// Pi ▸ Context and tools.
    static let piContext = ["context", "deferTools", "codemode", "mcp"]
    /// Pi ▸ Subagents.
    static let piSubagents = ["nativeSubagents", "subagents"]

    static func title(_ bundled: HostSettings.BundledExtension) -> String {
        switch bundled.id {
        case "panes": "Terminals and agent tools"
        case "review": "Diff review"
        case "browser": "Browser"
        case "designReferences": "Design references"
        case "context": "Trim old tool output"
        case "deferTools": "Load rarely used tools on demand"
        case "codemode": "Codemode"
        case "mcp": "Load MCP tools on demand"
        case "nativeSubagents": "Native subagents"
        case "subagents": "Show subagent runs"
        case "usage": "Subscription usage"
        default: bundled.name
        }
    }

    static func note(_ id: String) -> String? {
        switch id {
        case "panes": "Panes, notifications, automations"
        case "codemode": "Batch tool calls in one script"
        case "mcp": "Tool search or codemode"
        case "usage": "Weekly limits beside each plan"
        default: nil
        }
    }

    /// The host's switches of `ids`, in that order.
    static func rows(_ ids: [String], in settings: HostSettings) -> [HostSettings.BundledExtension] {
        ids.compactMap { id in settings.bundledExtensions.first { $0.id == id } }
    }
}

/// Settings ▸ Agents on a host with harnesses (SplitAgents): the queue, the threads a thread starts, and the subagent
/// profiles, Shepherd's for every harness. How many run and what they start with are on Pi.
struct SharedAgentSections: View {
    let store: SettingsStore

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            QueueAndThreadSections(store: store, settings: settings, host: host)
            SettingsSection("Subagents") {
                SettingsCard { SubagentProfilesRow(store: store, host: host) }
            }
        }
    }
}

/// Agents' Queue and Threads a thread starts, on either layout.
private struct QueueAndThreadSections: View {
    let store: SettingsStore
    let settings: HostSettings
    let host: SettingsHost

    var body: some View {
        SettingsSection("Queue") {
            SettingsCard {
                SettingsControlRow("Send queued messages", note: "All at once sends one turn in queue order.") {
                    SettingsPicker("Send queued messages", selection: settings.queueDelivery, options: [.oneAtATime, .all],
                                   title: HostSettingsPresentation.title) { store.hostSettings.post(.queueDelivery($0), on: host) }
                }
            }
        }
        if host.serves(RemoteProtocol.hostSettingsSubThreadsCapability) {
            SettingsSection("Child threads") {
                SettingsCard {
                    SettingsSwitchRow("Threads can start threads",
                                      note: "Up to three levels. When off, threads can start others only when you ask.",
                                      isOn: settings.threadsStartThreads) { store.hostSettings.post(.threadsStartThreads($0), on: host) }
                    SettingsControlRow("Where they work", note: "Default when the parent doesn’t specify.") {
                        SettingsPicker("Where they work", selection: settings.subThreadPlace, options: SpawnPlace.allCases,
                                       title: { $0 == .checkout ? "Same checkout" : "New worktree" }) { store.hostSettings.post(.subThreadPlace($0), on: host) }
                    }
                }
                SettingsFootnote("Applies on next launch.")
            }
        }
    }
}

/// Settings ▸ Tools on a host with harnesses (SplitTools), after the MCP servers: how the agent uses them, and Shepherd's own
/// tools, which every harness gets. Pi's extensions and / menu are on Pi.
struct ShepherdToolSections: View {
    let store: SettingsStore

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            let post: (HostSettingChange) -> Void = { store.hostSettings.post($0, on: host) }
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SettingsSection("Configuration") {
                    SettingsCard {
                        SettingsSwitchRow("Also use a repo’s .mcp.json", note: "When off, all repos use only the host’s servers.",
                                          isOn: settings.mcpProjectConfig) { post(.mcpProjectConfig($0)) }
                    }
                }
            }
            SettingsSection("Shepherd tools") {
                SettingsCard {
                    ForEach(BundledSwitch.rows(BundledSwitch.shepherdTools, in: settings).filter { $0.id != "designReferences" || settings.designToolEnabled }) { bundled in
                        SettingsSwitchRow(BundledSwitch.title(bundled), note: BundledSwitch.note(bundled.id), isOn: bundled.on) {
                            post(.bundledExtension(id: bundled.id, on: $0))
                        }
                    }
                    // While its experiment is on; the experiment's switch itself stays in Experiments.
                    if settings.computerUseEnabled, host.serves(RemoteProtocol.computerUseExperimentCapability) {
                        SettingsSwitchRow("Computer use", note: "Clicks and types in the apps you allow", isOn: true) { post(.computerUseEnabled($0)) }
                    }
                }
            }
        }
    }
}

/// Settings ▸ Pi, after its accounts and extensions (SplitPhonePi): its / menu, how it manages context and tools, and its
/// native subagents.
struct PiEngineSections: View {
    let store: SettingsStore
    @State private var listing = ModelListing(models: [], defaultModel: nil)

    var body: some View {
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            let post: (HostSettingChange) -> Void = { store.hostSettings.post($0, on: host) }
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SettingsSection("Slash commands") {
                    SettingsCard { SlashCommandsLink(commands: settings.slashCommands, hidden: Set(settings.hiddenSlashCommands)) }
                }
            }
            SettingsSection("Context and tools") {
                SettingsCard {
                    if host.serves(RemoteProtocol.hostSettingsAgentDefaultsCapability) {
                        SettingsControlRow("Compact at") {
                            SettingsPicker("Compact at", selection: settings.compactAtPercent, options: [Int?.none] + HostSettings.compactAtChoices.map { Int?($0) },
                                           title: { $0.map { "\($0)%" } ?? "Agent’s default" }) { post(.compactAtPercent($0)) }
                        }
                    }
                    ForEach(BundledSwitch.rows(BundledSwitch.piContext, in: settings)) { bundled in
                        SettingsSwitchRow(BundledSwitch.title(bundled), note: BundledSwitch.note(bundled.id), isOn: bundled.on) {
                            post(.bundledExtension(id: bundled.id, on: $0))
                        }
                    }
                }
                SettingsFootnote("Applies on next launch.")
            }
            SettingsSection("Subagents") {
                SettingsCard {
                    ForEach(BundledSwitch.rows(BundledSwitch.piSubagents, in: settings)) { bundled in
                        SettingsSwitchRow(BundledSwitch.title(bundled), note: BundledSwitch.note(bundled.id), isOn: bundled.on) {
                            post(.bundledExtension(id: bundled.id, on: $0))
                        }
                    }
                    if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                        SubagentDefaultRows(defaults: settings.subagentDefaults, listing: listing, hostID: host.id, piTitles: true) { post(.subagentDefaults($0)) }
                    }
                }
                SettingsFootnote("Explicit settings and profile values override these defaults.")
            }
            ModelCatalogLoader(store: store, id: host.id, listing: $listing)
        }
    }
}

/// Pi ▸ Subscriptions' last row: Shepherd's Anthropic and Codex usage beside each plan.
struct PiUsageRow: View {
    let store: SettingsStore

    var body: some View {
        if let host = store.settingsHost, case .loaded(let settings) = store.hostSettings.state(of: host),
           let usage = settings.bundledExtensions.first(where: { $0.id == "usage" }) {
            SettingsSwitchRow(BundledSwitch.title(usage), note: BundledSwitch.note(usage.id), isOn: usage.on) {
                store.hostSettings.post(.bundledExtension(id: usage.id, on: $0), on: host)
            }
        }
    }
}

/// Tools' row for the slash commands: how many are on; opens their screen.
private struct SlashCommandsLink: View {
    let commands: [NativeCommand]
    let hidden: Set<String>
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let off = commands.filter { hidden.contains($0.name) }.count
        Button { navigator.open(.settings(.slashCommands)) } label: {
            SettingsNavRow("Commands in the / menu", note: commands.isEmpty ? "None listed yet" : "\(commands.count - off) on, \(off) off", value: "Manage")
        }
        .buttonStyle(.shRow(radius: 0))
    }
}

/// Settings ▸ Pi ▸ Slash commands (Tools on a host that predates `harnesses.v1`): every command the host's pi listed, each with a switch.
struct SlashCommandsScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Slash commands", store: store) {
            HostSettingsBody(store: store, explanation: nil) { settings, host in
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
        HostSettingsBody(store: store, explanation: nil) { settings, host in
            if host.serves(RemoteProtocol.hostSettingsV2Capability) {
                SettingsSection("Options") {
                    SettingsCard {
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
        SettingsSection("Slash commands") {
            if commands.isEmpty {
                SettingsFootnote("Commands show here once an agent on the host has listed them.")
            } else {
                SettingsCard {
                    ForEach(commands, id: \.name) { command in
                        SettingsSwitchRow("/" + command.name, note: command.description, isOn: !hidden.contains(command.name)) {
                            toggle(command.name, $0)
                        }
                    }
                }
                SettingsFootnote("Off leaves a command out of the / menu; typing it still runs it.")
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

/// A host's settings as sections: an explanation, which host they change when there are several,
/// then the host's settings once read, or why they can't be shown.
struct HostSettingsBody<Content: View>: View {
    let store: SettingsStore
    let explanation: String?
    @ViewBuilder let content: (HostSettings, SettingsHost) -> Content

    var body: some View {
        let host = store.settingsHost
        VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
            if let explanation {
                SettingsLead(explanation)
            }
            if let problem = store.hostSettings.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { store.hostSettings.dismissProblem() }.buttonStyle(.settingsPill)
                }
            }
            if let host {
                switch store.hostSettings.state(of: host) {
                case .loaded(let settings):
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
                .toggleStyle(.settingsSwitch)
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

    init(_ label: String, selection: Option, options: [Option], title: @escaping (Option) -> String,
         choose: @escaping (Option) -> Void) {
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
            SettingsMenuLabel(title(selection))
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
