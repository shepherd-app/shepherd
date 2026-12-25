import Observation
import ShepherdProtocol
import ShepherdSessions
import ShepherdUI
import SwiftUI

/// The cards of one harness's own settings (`HarnessSettings`), on its Settings page.
struct HarnessOptionGroups: View {
    let settings: AppSettings
    let harness: String
    var groups = HarnessSetting.Group.allCases
    /// Pi's three settings that live in its settings.json.
    var piLimits: PiLimitsModel?

    var body: some View {
        ForEach(HarnessSettings.sections(of: harness, in: groups)) { section in
            SettingsGroup(title: section.title, footnote: section.footnote) {
                ForEach(section.rows) { row in
                    HarnessOptionRow(setting: row, shown: row.shown(in: values(for: row))) { choose($0, for: row) }
                }
            }
            .settingsScrollTarget(Self.id(harness, section.group))
        }
    }

    static func id(_ harness: String, _ group: HarnessSetting.Group) -> String {
        "settings.\(harness).\(HarnessSettings.title(of: group))"
    }

    private func values(for row: HarnessSetting) -> HarnessSettings.Values {
        row.isPiFile ? ["pi": piLimits?.values ?? [:]] : settings.harnessOptions
    }

    private func choose(_ value: String, for row: HarnessSetting) {
        if row.isPiFile {
            piLimits?.set(row, to: value)
        } else {
            settings.set(row, to: value)
        }
    }
}

private struct HarnessOptionRow: View {
    let setting: HarnessSetting
    let shown: String
    let choose: (String) -> Void

    var body: some View {
        SettingsRow(title: setting.title, subtitle: setting.subtitle, wrapsSubtitle: true) {
            switch setting.control {
            case .toggle:
                SettingsSwitch(label: setting.title,
                               isOn: Binding(get: { shown == HarnessSetting.on }, set: { choose($0 ? HarnessSetting.on : HarnessSetting.off) }))
            case .menu(let choices):
                SHPopupMenu(setting.title(of: shown), minWidth: 0) {
                    ForEach(choices, id: \.value) { choice in
                        Button(choice.title) { choose(choice.value) }
                    }
                }
                .accessibilityLabel(setting.title)
                // macOS 27.2 drops a native menu button's label, so a group around it says the name too.
                .accessibilityElement(children: .contain)
                .accessibilityLabel(setting.title)
            }
        }
    }
}

/// What Shepherd's pi `settings.json` says for Settings ▸ Pi ▸ Limits (`PiLimits`), read and written off main.
@MainActor @Observable
final class PiLimitsModel {
    private(set) var values: [String: String] = [:]
    private(set) var problem: String?
    @ObservationIgnored private let home: PiHome

    init(home: PiHome) { self.home = home }

    func load() async {
        let home = home
        values = await withCheckedContinuation { done in
            PiLimits.queue.async { done.resume(returning: PiLimits.values(in: home)) }
        }
    }

    /// Shows the choice at once, then writes it.
    func set(_ setting: HarnessSetting, to value: String) {
        values = HarnessSettings.changing(["pi": values], harness: "pi", option: setting.option, to: value)["pi"] ?? [:]
        problem = nil
        let home = home
        PiLimits.queue.async { [weak self] in
            var failed: String?
            do { try PiLimits.set(setting.option, to: value, in: home) } catch { failed = "Couldn't save that in Pi’s settings." }
            let read = PiLimits.values(in: home)
            Task { @MainActor in
                self?.values = read
                self?.problem = failed
            }
        }
    }
}
