import SwiftUI
import ShepherdCore
import ShepherdUI
import ShepherdProtocol
import ShepherdSessions
import ShepherdRemote

/// Settings ▸ Pi (SplitPiEngine): everything that is pi's own, on one page. Its switch, the accounts it runs on
/// (Subscription usage ends Subscriptions), the extensions it loads and its / menu, how it manages its context and
/// tools, its native subagents, and Shepherd's copy of it. Shepherd's own tools are on Tools, for every harness.
/// Shepherd is isolated from standalone pi: nothing is imported from the terminal pi.
struct PiSettings: View {
    /// Shepherd's pi on this Mac: its version and home.
    let pi: PiSetup
    let yourPi: YourPiModel
    let auth: PiAuthStore
    let instructions: InstructionsModel
    @Bindable var settings: AppSettings
    /// The commands summary for Slash commands' row ("41 on, 3 off").
    var slashSummary: String? = nil
    /// Scrolls this page to Extensions (Sign-in's Add a provider).
    var openExtensions: (() -> Void)? = nil
    /// Scrolls this page to one extension (a provider's Show the extension).
    var openExtension: ((String) -> Void)? = nil
    /// Opens Settings ▸ Pi ▸ Slash commands.
    var manageSlashCommands: () -> Void = {}

    /// Where links and search hits scroll on this page (`settingsScrollTarget`).
    static let slashCommandsID = "settings.pi.slashCommands"
    static let instructionsID = "settings.pi.instructions"
    static let contextID = "settings.pi.context"
    static let subagentsID = "settings.pi.subagents"
    static let shepherdPiID = "settings.pi.shepherdPi"

    var body: some View {
        SettingsPage(title: SettingsCatalog.Page.pi.title) {
            if let manager = settings.harnessManager, manager.managesPi {
                HarnessInstallationCard(manager: manager, settings: settings, id: "pi")
                if let version = manager.state("pi").version {
                    preferences(managedVersion: version)
                }
            } else {
                HarnessSwitchGroup(settings: settings, id: "pi", version: pi.engine.version)
                preferences(managedVersion: nil)
            }
        }
    }

    @ViewBuilder private func preferences(managedVersion: String?) -> some View {
        Group {
            PiSignInSettings(yourPi: yourPi, auth: auth, openExtensions: openExtensions, openExtension: openExtension) {
                SettingsRow(.subscriptionUsage) { SettingsSwitch(.subscriptionUsage, isOn: $settings.piUsageExtension) }
            }
            ExtensionsSettingsGroup(model: yourPi, auth: auth)
            SettingsCatalogGroup(.slashCommands) { row in
                SettingsDrillRow(title: row.title, subtitle: slashSummary, value: "Manage", action: manageSlashCommands)
            }
            .settingsScrollTarget(Self.slashCommandsID)
            SettingsGroup(title: "System prompt addendum", footnote: "Shared across Macs") {
                InstructionFileRow(model: instructions, file: .appendSystem)
            }
            .settingsScrollTarget(Self.instructionsID)
            .task { await instructions.refresh() }
            HarnessOptionGroups(settings: settings, harness: "pi", groups: [.behavior])
            PiContextSettings(settings: settings)
                .settingsScrollTarget(Self.contextID)
            PiLimitsSettings(settings: settings, home: pi.files)
            NativeSubagentSettings(settings: settings)
                .settingsScrollTarget(Self.subagentsID)
            SettingsGroup(title: "Shepherd’s pi") {
                PathRow(title: (managedVersion ?? pi.engine.version).map { "pi \($0)" } ?? "pi",
                        subtitle: managedVersion == nil ? "Included with Shepherd, updated with it" : "Installed on this Mac", url: pi.home)
                PiModelsRow(catalog: pi.catalog)
            }
            .settingsScrollTarget(Self.shepherdPiID)
        }
    }
}

/// Settings ▸ Pi ▸ Limits: the command time limit Shepherd sets, and what pi's own settings.json says of retries and waiting.
struct PiLimitsSettings: View {
    let settings: AppSettings
    @State private var model: PiLimitsModel

    init(settings: AppSettings, home: PiHome) {
        self.settings = settings
        _model = State(initialValue: PiLimitsModel(home: home))
    }

    var body: some View {
        Group {
            HarnessOptionGroups(settings: settings, harness: "pi", groups: [.limits], piLimits: model)
            if let problem = model.problem { SHInlineProblem(problem) }
        }
        .task { await model.load() }
    }
}

/// Settings ▸ Pi ▸ Context and tools: how full pi lets a context get, what it trims, and how it loads tools (its
/// tool search and codemode, for Shepherd's tools and the MCP servers in Tools). Pi reads them when it starts.
struct PiContextSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsCatalogGroup(.context) { row in
            switch row {
            case .compactAt:
                SettingsRow(row) {
                    SHPopupMenu(settings.compactAtPercent.map { "\($0)%" } ?? row.unsetTitle, minWidth: 0) {
                        ForEach(SettingsCatalog.compactAtChoices, id: \.0) { percent, title in
                            Button(title) { settings.compactAtPercent = percent }
                        }
                    }
                    .accessibilityLabel(row.label)
                    // macOS 27.2 drops a native menu button's label, so a group around it says the name too.
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(row.label)
                }
            case .trimToolOutput: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.trimToolOutput) }
            case .deferTools: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.deferTools) }
            case .codemode: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.codemode) }
            case .deferMCP: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piMCPExtension) }
            default: SettingsUndrawnRow(row: row)
            }
        }
    }
}

/// Settings ▸ Models ▸ Shepherd's pi ▸ Models (SettingsPiModels): checks pi.dev for a newer model catalog now instead of
/// at the host's daily check. pi writes the home's `models-store.json`, which the host's catalog
/// watches, so the model picker lists the new models on its next ask.
struct PiModelsRow: View {
    let catalog: PiModelCatalog
    @State private var state: RefreshState
    @State private var checked: Date?

    enum RefreshState { case idle, refreshing, current, failed }

    /// `state` other than idle only for previews of the row mid-refresh or after one.
    init(catalog: PiModelCatalog, state: RefreshState = .idle) {
        self.catalog = catalog
        _state = State(initialValue: state)
    }

    private var hint: String? {
        switch state {
        case .idle: checked.map { "Checked \(Self.checkedFormatter.string(from: $0))" }
        case .refreshing: "Checking pi.dev…"
        case .current: "Up to date · checked just now"
        case .failed: "Couldn't reach pi.dev. The models you already have still work."
        }
    }

    var body: some View {
        SettingsRow(title: "Models", subtitle: hint) {
            Button(action: refresh) {
                Text(state == .failed ? "Try again" : state == .refreshing ? "Refreshing…" : "Refresh models")
            }
            .buttonStyle(.sh(.secondary, size: .s))
            .disabled(state == .refreshing)
        }
        .task { await readChecked() }
    }

    private func refresh() {
        state = .refreshing
        let catalog = catalog
        Task {
            let ok = await Task.detached(priority: .userInitiated) { catalog.refresh() }.value
            state = ok ? .current : .failed
            await readChecked()
        }
    }

    private func readChecked() async {
        let catalog = catalog
        checked = await Task.detached(priority: .utility) { catalog.lastChecked }.value
    }

    /// "today at 9:41 AM", "yesterday at 6:02 PM", "Oct 3, 2026 at 8:15 AM".
    private static let checkedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        formatter.formattingContext = .middleOfSentence
        return formatter
    }()
}

/// Settings ▸ Pi ▸ Subagents: whether pi runs native subagents, whether the app shows them, and the defaults a
/// child run starts with. The profiles are Shepherd's, in Settings ▸ Agents.
struct NativeSubagentSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsCatalogGroup(.subagents, shown: settings.catalogShown) { row in
            switch row {
            case .nativeSubagents: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piNativeSubagents) }
            case .showSubagents: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.subagentDisplay) }
            case .subagentModel:
                SettingsRow(row) { HarnessModelField(title: row.label, selection: $settings.childModel, resetTitle: row.unsetTitle, forHelpers: true) }
            case .subagentThinking:
                SettingsRow(row) {
                    SHPopupMenu(settings.childThinking.isEmpty ? row.unsetTitle : settings.childThinking.capitalized, minWidth: 0) {
                        Button(row.unsetTitle) { settings.childThinking = "" }
                        Divider()
                        // The Mac's words here: "Xhigh", where `subagentThinkingChoices` says "Extra high".
                        ForEach(ThinkingLevel.allCases, id: \.self) { level in
                            Button(level.rawValue.capitalized) { settings.childThinking = level.rawValue }
                        }
                    }
                    .accessibilityLabel(row.label)
                }
            case .subagentContext:
                SettingsRow(row) {
                    SHSegmentedPicker(row.label, selection: $settings.childContext,
                                      options: SettingsCatalog.subagentContextChoices.map { ($0.0.rawValue, $0.1) })
                }
            default: SettingsUndrawnRow(row: row)
            }
        }
        .shAnimation(.disclosure, value: settings.piNativeSubagents)
    }
}
