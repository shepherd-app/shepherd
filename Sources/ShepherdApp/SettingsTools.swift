import SwiftUI
import ShepherdCore
import ShepherdUI
import ShepherdRemote

/// Settings ▸ Tools (SplitTools): what Shepherd gives every agent, whatever its harness. The MCP servers, how the
/// agent uses them, and Shepherd's own tools. Pi's extensions and its / menu are on Settings ▸ Pi.
struct ToolsSettings: View {
    var vm: ShepherdViewModel
    var store: MCPStore
    @Bindable var settings: AppSettings
    @Binding var toast: SHToast?

    var body: some View {
        MCPSettings(vm: vm, store: store, initiallyExpanded: nil, title: SettingsCatalog.Page.tools.title, toast: $toast) {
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
        SettingsCatalogGroup(.shepherdTools, shown: settings.catalogShown) { row in
            switch row {
            case .terminals: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piPanesExtension) }
            case .review: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piReviewExtension) }
            case .browser: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piBrowserExtension) }
            case .designReferences: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.piDesignReferences) }
            case .computerUse: SettingsRow(row) { SettingsSwitch(row, isOn: $settings.computerUseEnabled) }
            default: SettingsUndrawnRow(row: row)
            }
        }
    }
}
