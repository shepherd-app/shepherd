import SwiftUI
import ShepherdProtocol
import ShepherdUI

/// Settings ▸ Harnesses: the agents that can run a thread, one switch each. A model picker lists the models of the ones
/// that are on, and picking a model picks its harness.
struct HarnessSettings: View {
    let settings: AppSettings

    var body: some View {
        SettingsPage(title: "Harnesses") {
            SettingsGroup(title: "", footnote: "Turning one off hides its models. Threads already on it keep working.") {
                ForEach(settings.harnessRows) { harness in
                    SettingsRow(title: harness.name, subtitle: harness.note) {
                        SettingsSwitch(label: harness.name, isOn: Binding(get: { harness.on }, set: { settings.harnesses[harness.id] = $0 }))
                    }
                }
            }
        }
    }
}
