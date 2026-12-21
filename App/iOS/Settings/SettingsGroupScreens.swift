import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// The pages of Settings that gather what the phone kept apart (iPhone and iPad boards): each names
// and groups its sections as the Mac's page of the same name does.

/// Settings ▸ Models: what new threads and small jobs use. The providers are Pi's page now (Settings ▸ Pi); a host that predates
/// `harnesses.v1` has no Harnesses group, so its sign-in stays here first.
struct ModelsScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Models", store: store) {
            if !store.showsHarnesses { ProviderSections(store: store) }
            ModelDefaultsSections(store: store)
        }
    }
}

/// Settings ▸ Agents: the queue, the threads a thread starts, and the subagent profiles. Context and the subagent defaults are
/// pi's own, on Pi; a host that predates `harnesses.v1` keeps them here.
struct AgentsScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Agents", store: store) {
            if store.harnessLayout { SharedAgentSections(store: store) } else { AgentSettingsSections(store: store) }
        }
    }
}

/// Settings ▸ Tools: MCP servers, how the agent uses them, and Shepherd's own tools. Pi's extensions and slash commands are on
/// Pi; a host that predates `harnesses.v1` keeps them here.
struct ToolsScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Tools", store: store) {
            MCPSections(store: store)
            if store.harnessLayout { ShepherdToolSections(store: store) } else { ExtensionSections(store: store) }
        }
    }
}

/// The last row of Agents' Subagents card: the profiles' names and count, or that a harness that is on doesn't run them
/// yet (`HarnessSupport`); opens them.
struct SubagentProfilesRow: View {
    let store: SettingsStore
    let host: SettingsHost
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let config = store.hostConfig
        if config.canRead(host) {
            let profiles = config.profiles[host.id]
            let gap = HarnessSupport.note(.subagentProfiles, among: store.settings?.harnesses ?? [])
            Button { navigator.open(.settings(.subagents)) } label: {
                SettingsNavRow("Profiles", note: profiles.map { $0.map(\.name).joined(separator: ", ") },
                               value: gap ?? profiles.map { String($0.count) })
            }
            .buttonStyle(.shRow(radius: 0))
            .task(id: store.refreshes) { await config.refresh(.subagents, on: host) }
        }
    }
}
