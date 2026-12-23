import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdSessions
import ShepherdProtocol
import ShepherdRemote

// MARK: Agents

/// The model groups on Settings ▸ Models: new agents' defaults, text generation and image reading.
struct AgentModelGroups: View {
    /// This Mac's pi: its catalog and settings.json give the model choices and pi's default.
    let pi: PiSetup
    @Bindable private var settings: AppSettings
    /// pi's own default from its settings.json, read with the catalog (never in `body`).
    @State private var piDefaultModel: String?

    /// Tests and previews may supply isolated settings.
    init(pi: PiSetup, settings: AppSettings? = nil) {
        self.pi = pi
        self.settings = settings ?? .shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppLayout.settingsGroupSpacing) {
            SettingsGroup(title: "Defaults for new threads") {
                SettingsRow(title: "Model", subtitle: settings.defaultModel.isEmpty ? piDefaultModel.map { ModelNames.shared.name(of: $0) ?? $0 } : nil) {
                    HarnessModelField(title: "Default model", selection: $settings.defaultModel,
                                      resetTitle: "Use the agent’s default", onChoose: settings.preferNewThreadModel)
                }
                SettingsRow(title: "Thinking") {
                    SHPopupMenu(settings.defaultThinking.title, minWidth: 0) {
                        ForEach(ThinkingLevel.allCases, id: \.self) { level in
                            Button(level.title) { settings.defaultThinking = level }
                        }
                    }
                    .accessibilityLabel("Default thinking level")
                }
                SettingsRow(title: "Speed") {
                    SHSegmentedPicker("Speed for new threads", selection: $settings.defaultServiceTier,
                                      options: ServiceTier.allCases.map { ($0, $0.title) })
                }
            }
            SettingsGroup(title: "Small jobs") {
                SettingsRow(title: "Short text", subtitle: "Titles, commit messages and suggested prompts") {
                    HarnessModelField(title: "Text generation model", selection: $settings.textGenerationModel, resetTitle: "Automatic", explicitHarness: true)
                }
                SettingsRow(title: "Suggested prompts", subtitle: "Shows a next prompt in the empty composer when a turn ends") {
                    SettingsSwitch(label: "Suggested prompts", isOn: $settings.promptSuggestions)
                }
                SettingsRow(title: "Describe images for", subtitle: "Used when a thread’s model can’t see images") {
                    HarnessModelField(title: "Image reading model", selection: $settings.visionModel, resetTitle: "Automatic", imagesOnly: true, explicitHarness: true)
                }
            }
        }
        .shControlScale(.settings)
        .task {
            let pi = pi
            piDefaultModel = await Task.detached(priority: .userInitiated) { PiConfig.defaultModel(in: pi.home) }.value
        }
    }
}

/// Settings ▸ Agents (SplitAgents): how Shepherd runs agents on every harness. The queue, the threads a thread starts, and
/// the subagent profiles. How many subagents run and what they start with are pi's own, on Settings ▸ Pi.
struct AgentSettings: View {
    @Bindable private var settings: AppSettings
    /// The profiles' names, for Profiles' hint; empty until the list is read.
    var profiles: [String] = []
    /// Opens Settings ▸ Agents ▸ Profiles.
    let editProfiles: () -> Void

    /// Tests and previews may supply isolated settings.
    init(settings: AppSettings? = nil, profiles: [String] = [], editProfiles: @escaping () -> Void = {}) {
        self.settings = settings ?? .shared
        self.profiles = profiles
        self.editProfiles = editProfiles
    }

    var body: some View {
        SettingsPage(title: "Agents") {
            SettingsGroup(title: "Queue") {
                SettingsRow(title: "Send queued messages") {
                    SHSegmentedPicker("When a turn ends, send the queue", selection: $settings.queueDelivery,
                                      options: [(NativeQueueMode.oneAtATime, "One per turn"), (.all, "All at once")])
                }
            }
            SettingsGroup(title: "Child threads") {
                SettingsRow(title: "Threads can start threads", subtitle: "Up to three levels") {
                    SettingsSwitch(label: "Threads can start threads", isOn: $settings.threadsStartThreads)
                }
                SettingsRow(title: "Where they work") {
                    SHSegmentedPicker("Where they work", selection: $settings.subThreadPlace,
                                      options: [(SpawnPlace.checkout, "Same checkout"), (.worktree, "New worktree")])
                }
            }
            SettingsGroup(title: "Subagents") {
                SettingsDrillRow(title: "Profiles", subtitle: profiles.isEmpty ? nil : profiles.joined(separator: ", "),
                                 accessibilityName: HarnessSupport.note(.subagentProfiles, among: settings.harnessRows).map { "Profiles, \($0)" },
                                 action: editProfiles) {
                    HarnessGapNote(feature: .subagentProfiles, harnesses: settings.harnessRows)
                }
            }
        }
    }

    /// "Default", or "80%": the label for a Compact at choice.
    static func compactAtTitle(_ percent: Int?, defaultLabel: String = "Default") -> String {
        percent.map { "\($0)%" } ?? defaultLabel
    }
}
