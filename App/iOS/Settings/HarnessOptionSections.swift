import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI

// A harness's own settings (`HarnessSettings`) on its page: the Mac's cards, words and choices, changing the page's Mac.

extension SettingsStore {
    /// Whether Ask before acting is on for `harness` on `host`; nil while the host's settings aren't read, as for one that
    /// is away, so nothing there says how its threads run.
    func asksFirst(_ harness: String, on host: SettingsHost) -> Bool? {
        hostSettings.settings(of: host).map { HarnessSettings.asksFirst(harness, in: $0.harnessOptions) }
    }
}

/// A harness page's own cards, under its accounts, saying first which Mac they change when there are several. Nothing while
/// the host's settings aren't read, or for a host that doesn't have them.
struct HarnessOptionSections: View {
    let store: SettingsStore
    let harness: String
    let host: SettingsHost

    var body: some View {
        let rows = HarnessOptionCards.rows(of: harness, on: host)
        if !rows.isEmpty, let settings = store.hostSettings.settings(of: host) {
            VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                if store.hosts.count > 1,
                   let line = SettingsCatalog.reachLine([], host: host.name, sharing: store.fleet.sharing[host.id], options: rows) {
                    SettingsLead(line)
                }
                HarnessOptionCards(store: store, harness: harness, settings: settings, host: host)
            }
            .task(id: host.id) {
                if store.hosts.count > 1 { await store.fleet.readSharing(host) }
            }
        }
    }
}

struct HarnessOptionCards: View {
    let store: SettingsStore
    let harness: String
    var groups = HarnessSetting.Group.allCases
    let settings: HostSettings
    let host: SettingsHost

    static func rows(of harness: String, on host: SettingsHost) -> [HarnessSetting] {
        host.serves(RemoteProtocol.hostSettingsHarnessOptionsCapability) ? HarnessSettings.settings(of: harness) : []
    }

    var body: some View {
        if host.serves(RemoteProtocol.hostSettingsHarnessOptionsCapability) {
            ForEach(HarnessSettings.sections(of: harness, in: groups)) { section in
                SettingsSection(section.title) {
                    SHListCard {
                        ForEach(section.rows) { row($0) }
                    }
                    if let footnote = section.footnote { SettingsFootnote(footnote) }
                }
            }
        }
    }

    @ViewBuilder private func row(_ setting: HarnessSetting) -> some View {
        let shown = setting.shown(in: settings.harnessOptions)
        switch setting.control {
        case .toggle:
            SettingsSwitchRow(setting.title, note: setting.subtitle, isOn: shown == HarnessSetting.on) { on in
                post(setting, on ? HarnessSetting.on : HarnessSetting.off)
            }
        case .menu(let choices):
            SettingsControlRow(setting.title, note: setting.subtitle, wrappingValue: true) {
                SettingsPicker(setting.title, selection: shown, options: choices.map(\.value), title: setting.title(of:), wraps: true) {
                    post(setting, $0)
                }
            }
        }
    }

    private func post(_ setting: HarnessSetting, _ value: String) {
        store.hostSettings.post(.harnessOption(harness: setting.harness, option: setting.option, value: value), on: host)
    }
}
