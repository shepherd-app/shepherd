import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Settings ▸ Harnesses on iPhone and iPad (HarnessSettings): the agents each host can run threads on, one switch each
/// (`harnesses.v1`). A model picker lists the models of the ones that are on, and picking a model picks its harness.
struct HarnessesScreen: View {
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        SettingsPageScaffold("Harnesses", lead: "The agents that run your threads.", store: store) {
            if store.harnessHosts.isEmpty {
                SettingsFootnote(store.hosts.contains(where: \.isConnected)
                    ? "Your hosts' Shepherd is too old to choose harnesses. Update it to choose them here."
                    : "No host is online. Harnesses appear once one is back.")
            }
            ForEach(store.harnessHosts) { host in
                SettingsSection(store.hosts.count > 1 ? "On \(host.name)" : "On this host") {
                    if let settings = store.hostSettings.settings(of: host) {
                        SettingsCard {
                            ForEach(settings.harnesses) { harness in
                                ExperimentRow(title: harness.name, isOn: harness.on, label: "\(harness.name) on \(host.name)", text: harness.note) {
                                    _ = store.hostSettings.post(.harness(id: harness.id, on: $0), on: host)
                                }
                            }
                        }
                        SettingsFootnote("Turning one off hides its models. Threads already on it keep working. Kestrel threads don't have Shepherd's tools, skills or slash commands yet, and can't be searched, forked or moved.")
                    } else {
                        SettingsFootnote("Reading harnesses on \(host.name)…")
                    }
                }
            }
            if let problem = store.hostSettings.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { store.hostSettings.dismissProblem() }.buttonStyle(.settingsPill)
                }
            }
        }
    }
}
