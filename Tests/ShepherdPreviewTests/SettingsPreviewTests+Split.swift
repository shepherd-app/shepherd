import Foundation
import ShepherdProtocol
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// The Settings split (SplitRail, SplitPiEngine, SplitTools, SplitAgents, SplitKestrel, SplitSpace, SplitSearch): Shepherd's
/// own settings on its pages, each harness's on its page under Harnesses, with Kestrel on so the pages note what it lacks.
extension SettingsPreviewTests {
    @Test(arguments: [(SettingsSection.pi, 4600.0), (.tools, 1300), (.agents, 900), (.kestrel, AppLayout.settingsModalHeight), (.hooks, 900),
                      (.piSlashCommands, 900)])
    func settingsSplit(section: SettingsSection, height: CGFloat) async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        workspace.settings.harnesses = ["kestrel": true]
        workspace.settings.computerUseEnabled = section == .tools
        workspace.settings.designToolEnabled = section == .tools
        workspace.vm.settingsSection = section
        let kestrel: [HostProviderStatus] = [
            .init(id: "openai", name: "OpenAI", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Plus · sam.rivera@example.com"),
            .init(id: "gemini", name: "Google Cloud", badge: "Subscription", auth: .notSignedIn),
            .init(id: "anthropic", name: "Anthropic", badge: "API key", auth: .apiKey, detail: "Key saved in Kestrel"),
            .init(id: "deepseek", name: "DeepSeek", badge: "API key", auth: .environment, detail: "DEEPSEEK_API_KEY"),
        ]
        try await Preview.render("settings-split-\(section.rawValue)", size: CGSize(width: AppLayout.settingsModalWidth, height: height)) {
            SettingsView(vm: workspace.vm, kestrelPreview: section == .kestrel ? kestrel : nil)
        }
    }

    @Test func museSubscription() async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        let now = Date().timeIntervalSince1970
        for signedIn in [false, true] {
            var row = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: signedIn ? .signedIn : .notSignedIn)
            row.usageObservedAt = now
            row.usage = [.init(name: "5-hour", usedPercent: 38, resetsAt: now + 3600),
                         .init(name: "Week", usedPercent: 16, resetsAt: now + 172800)]
            let rows = [row, HostProviderStatus(id: "meta-api", name: "Meta", badge: "API key", auth: .notSignedIn)]
            try await Preview.render("settings-muse-" + (signedIn ? "signed-in" : "ready"),
                                     size: CGSize(width: 740, height: AppLayout.settingsModalHeight)) {
                HarnessAccountSettings(vm: workspace.vm, engine: .muse, preview: rows)
            }
        }
    }

    /// "subagent" lists Pi's switches, Agents' Profiles and a space's profiles under their pages (SplitSearch).
    func settingsSplitSearch() async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        workspace.settings.harnesses = ["kestrel": true]
        workspace.vm.settingsSection = .pi
        try await Preview.render("settings-split-search", size: CGSize(width: AppLayout.settingsModalWidth, height: AppLayout.settingsModalHeight)) {
            SettingsView(vm: workspace.vm, search: "subagent")
        }
    }

    /// A space's page (SplitSpace): Instructions, Skills and tools (Shepherd's, with what Kestrel lacks noted), then Pi's.
    @Test(arguments: [false, true])
    func settingsSplitSpace(kestrel: Bool) async throws {
        let world = try await ProjectsPreviewWorld(detail: true)
        defer { world.stop() }
        world.vm.settings.harnesses = ["kestrel": kestrel]
        let project = try #require(world.vm.projects.rows.first { $0.project.name == "payments" && $0.host.id == "local" })
        await world.vm.projects.open(project)
        try await Preview.render("settings-split-space" + (kestrel ? "-kestrel" : ""), size: CGSize(width: AppLayout.settingsModalWidth, height: 1300)) {
            SettingsView(vm: world.vm)
        }
    }

    /// A space's Prompt templates, opened from its own row: one kind, no kind tabs.
    func settingsSplitSpacePrompts() async throws {
        let world = try await ProjectsPreviewWorld(detail: true)
        defer { world.stop() }
        let project = try #require(world.vm.projects.rows.first { $0.project.name == "payments" && $0.host.id == "local" })
        await world.vm.projects.open(project)
        world.vm.projects.resources.kind = .prompt
        await world.vm.projects.navigate(.category(.skills))
        try await Preview.render("settings-split-space-prompts", size: CGSize(width: AppLayout.settingsModalWidth, height: AppLayout.settingsModalHeight)) {
            SettingsView(vm: world.vm)
        }
    }
}
