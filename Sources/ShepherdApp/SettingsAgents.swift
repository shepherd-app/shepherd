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
            SettingsCatalogGroup(.newThreads) { row in
                switch row {
                case .model:
                    SettingsRow(row, hint: settings.defaultModel.isEmpty ? piDefaultModel.map { ModelNames.shared.name(of: $0) ?? $0 } : nil) {
                        HarnessModelField(title: row.label, selection: $settings.defaultModel,
                                          resetTitle: row.unsetTitle, onChoose: settings.preferNewThreadModel)
                    }
                case .thinking:
                    SettingsRow(row) {
                        SHPopupMenu(settings.defaultThinking.title, minWidth: 0) {
                            ForEach(SettingsCatalog.thinkingChoices, id: \.0) { level, title in
                                Button(title) { settings.defaultThinking = level }
                            }
                        }
                        .accessibilityLabel(row.label)
                    }
                case .speed:
                    SettingsRow(row) {
                        SHSegmentedPicker(row.label, selection: $settings.defaultServiceTier, options: SettingsCatalog.speedChoices)
                    }
                default: SettingsUndrawnRow(row: row)
                }
            }
            SettingsCatalogGroup(.smallJobs) { row in
                switch row {
                case .shortText:
                    SettingsRow(row) {
                        HarnessModelField(title: row.label, selection: $settings.textGenerationModel, resetTitle: row.unsetTitle, job: .shortText, explicitHarness: true)
                    }
                case .suggestedPrompts:
                    SettingsRow(row) { SettingsSwitch(row, isOn: $settings.promptSuggestions) }
                case .imageDescriptions:
                    SettingsRow(row) {
                        HarnessModelField(title: row.label, selection: $settings.visionModel, resetTitle: row.unsetTitle, imagesOnly: true, job: .imageReading, explicitHarness: true)
                    }
                default: SettingsUndrawnRow(row: row)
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
        SettingsPage(title: SettingsCatalog.Page.agents.title) {
            ForEach(SettingsCatalog.groups(on: .agents)) { group in
                SettingsCatalogGroup(group) { row in
                    switch row {
                    case .sendQueued:
                        SettingsRow(row) {
                            SHSegmentedPicker(row.label, selection: $settings.queueDelivery, options: SettingsCatalog.queueChoices)
                        }
                    case .threadsStartThreads:
                        SettingsRow(row) { SettingsSwitch(row, isOn: $settings.threadsStartThreads) }
                    case .threadPlace:
                        SettingsRow(row) {
                            SHSegmentedPicker(row.label, selection: $settings.subThreadPlace, options: SettingsCatalog.threadPlaceChoices)
                        }
                    case .profiles:
                        SettingsDrillRow(title: row.title, subtitle: profiles.isEmpty ? nil : profiles.joined(separator: ", "),
                                         accessibilityName: HarnessSupport.note(.subagentProfiles, among: settings.harnessRows).map { "\(row.title), \($0)" },
                                         action: editProfiles) {
                            HarnessGapNote(feature: .subagentProfiles, harnesses: settings.harnessRows)
                        }
                    default: SettingsUndrawnRow(row: row)
                    }
                }
            }
        }
    }
}
