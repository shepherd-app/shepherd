import SwiftUI
import ShepherdCore
import ShepherdUI
import ShepherdSessions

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
        SettingsPage(title: "Pi") {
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
                SettingsRow(title: "Subscription usage", subtitle: "Weekly limits beside Anthropic and OpenAI Codex") {
                    SettingsSwitch(label: "Subscription usage", isOn: $settings.piUsageExtension)
                }
            }
            ExtensionsSettingsGroup(model: yourPi, auth: auth)
            SettingsGroup(title: "Slash commands") {
                SettingsDrillRow(title: "Commands in the / menu", subtitle: slashSummary, value: "Manage", action: manageSlashCommands)
            }
            .settingsScrollTarget(Self.slashCommandsID)
            SettingsGroup(title: "System prompt addendum", footnote: "Shared across Macs") {
                InstructionFileRow(model: instructions, file: .appendSystem)
            }
            .settingsScrollTarget(Self.instructionsID)
            .task { await instructions.refresh() }
            PiContextSettings(settings: settings)
                .settingsScrollTarget(Self.contextID)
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

/// Settings ▸ Pi ▸ Context and tools: how full pi lets a context get, what it trims, and how it loads tools (its
/// tool search and codemode, for Shepherd's tools and the MCP servers in Tools). Pi reads them when it starts.
struct PiContextSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsGroup(title: "Context and tools", footnote: "Applies on next launch.") {
            SettingsRow(title: "Compact at") {
                SHPopupMenu(Self.compactAtTitle(settings.compactAtPercent), minWidth: 0) {
                    Button(Self.compactAtTitle(nil)) { settings.compactAtPercent = nil }
                    ForEach(PiCompactionThreshold.choices, id: \.self) { percent in
                        Button(Self.compactAtTitle(percent)) { settings.compactAtPercent = percent }
                    }
                }
                .accessibilityLabel("Compact at")
                // macOS 27.2 drops a native menu button's label, so a group around it says the name too.
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Compact at")
            }
            SettingsRow(title: "Trim old tool output") {
                SettingsSwitch(label: "Trim old tool output from the model's context", isOn: $settings.trimToolOutput)
            }
            SettingsRow(title: "Load rarely used tools on demand") {
                SettingsSwitch(label: "Defer rarely used tools", isOn: $settings.deferTools)
            }
            SettingsRow(title: "Codemode", subtitle: "Batch tool calls in one script") {
                SettingsSwitch(label: "Codemode", isOn: $settings.codemode)
            }
            SettingsRow(title: "Load MCP tools on demand", subtitle: "Tool search or codemode for the servers in Tools") {
                SettingsSwitch(label: "Load MCP tools on demand", isOn: $settings.piMCPExtension)
            }
        }
    }

    /// "Default", or "80%": the label for a Compact at choice.
    private static func compactAtTitle(_ percent: Int?) -> String {
        percent.map { "\($0)%" } ?? "Default"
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
        SettingsGroup(title: "Subagents", footnote: "Explicit settings and profile values override these defaults.") {
            SettingsRow(title: "Native subagents") {
                SettingsSwitch(label: "Native subagents", isOn: $settings.piNativeSubagents)
            }
            SettingsRow(title: "Show subagent runs") {
                SettingsSwitch(label: "Subagent display", isOn: $settings.subagentDisplay)
            }
            if settings.piNativeSubagents {
                SettingsRow(title: "Run at most", subtitle: "Per parent, workflows included") {
                    SHStepper("Concurrency", value: $settings.childConcurrency, in: 1...16)
                }
                SettingsRow(title: "Model") {
                    HarnessModelField(title: "Subagent model", selection: $settings.childModel, resetTitle: "Inherit parent")
                }
                SettingsRow(title: "Thinking") {
                    SHPopupMenu(settings.childThinking.isEmpty ? "Inherit parent" : settings.childThinking.capitalized, minWidth: 0) {
                        Button("Inherit parent") { settings.childThinking = "" }
                        Divider()
                        ForEach(["off", "minimal", "low", "medium", "high", "xhigh", "max"], id: \.self) { level in
                            Button(level.capitalized) { settings.childThinking = level }
                        }
                    }
                    .accessibilityLabel("Subagent thinking")
                }
                SettingsRow(title: "Context") {
                    SHSegmentedPicker("Context", selection: $settings.childContext, options: [("fresh", "Fresh"), ("fork", "Fork")])
                }
            }
        }
        .shAnimation(.disclosure, value: settings.piNativeSubagents)
    }
}
