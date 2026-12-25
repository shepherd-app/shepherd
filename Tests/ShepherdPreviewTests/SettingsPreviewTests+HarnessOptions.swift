import ShepherdProtocol
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Each harness page's own settings (the HarnessSettings boards), untouched, then Codex with Ask before acting on.
extension SettingsPreviewTests {
    @Test(arguments: [("pi", SettingsSection.pi, 4200.0), ("kestrel", .kestrel, 900), ("claude", .claude, 1600), ("codex", .codex, 1600),
                      ("muse", .muse, 1100), ("antigravity", .antigravity, 1000), ("codex-asks", .codex, 1600)])
    func harnessSettings(name: String, section: SettingsSection, height: CGFloat) async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        workspace.settings.harnesses = ["kestrel": true]
        if name == "codex-asks", let ask = HarnessSettings.setting("codex", HarnessSettings.Option.askFirst) {
            workspace.settings.set(ask, to: HarnessSetting.on)
        }
        workspace.vm.settingsSection = section
        try await Preview.render("harness-settings-\(name)", size: CGSize(width: AppLayout.settingsModalWidth, height: height)) {
            SettingsView(vm: workspace.vm, kestrelPreview: section == .kestrel ? [] : nil)
        }
    }
}
