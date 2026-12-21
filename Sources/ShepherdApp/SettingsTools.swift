import SwiftUI
import ShepherdCore
import ShepherdUI

/// Settings ▸ Tools (SplitTools): what Shepherd gives every agent, whatever its harness. The MCP servers, how the
/// agent uses them, and Shepherd's own tools. Pi's extensions and its / menu are on Settings ▸ Pi.
struct ToolsSettings: View {
    var vm: ShepherdViewModel
    var store: MCPStore
    @Bindable var settings: AppSettings

    var body: some View {
        MCPSettings(vm: vm, store: store, initiallyExpanded: nil, title: "Tools") {
            ShepherdToolsSettings(settings: settings)
        }
        .shControlScale(.settings)
    }
}

/// Settings ▸ Tools ▸ Shepherd tools: the tools Shepherd serves every thread, with a switch for each. Computer use is
/// here while its experiment is on. Peer tools need no separate permission setting.
struct ShepherdToolsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsGroup(title: "Shepherd tools", footnote: "Every harness gets these. Pi’s extensions and / menu are in Pi.") {
            SettingsRow(title: "Terminals and agent tools", subtitle: "Panes, notifications, automations") {
                SettingsSwitch(label: "Terminals and agent tools", isOn: $settings.piPanesExtension)
            }
            SettingsRow(title: "Diff review") {
                SettingsSwitch(label: "Diff review tool", isOn: $settings.piReviewExtension)
            }
            SettingsRow(title: "Browser", subtitle: "Screenshots and clicks") {
                SettingsSwitch(label: "Browser tools", isOn: $settings.piBrowserExtension)
            }
            if settings.designToolEnabled {
                SettingsRow(title: "Design references") {
                    SettingsSwitch(label: "Design references", isOn: $settings.piDesignReferences)
                }
            }
            if settings.computerUseEnabled {
                SettingsRow(title: "Computer use", subtitle: "Clicks and types in the apps you allow") {
                    SettingsSwitch(label: "Computer use", isOn: $settings.computerUseEnabled)
                }
            }
        }
    }
}
