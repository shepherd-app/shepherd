import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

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
        try await Preview.render("settings-muse-check-failed", size: CGSize(width: 740, height: AppLayout.settingsModalHeight)) {
            HarnessAccountSettings(vm: workspace.vm, engine: .muse, preview: [
                .init(id: "meta", name: "Meta", badge: "Subscription", auth: .checkFailed,
                      problem: "Couldn’t access Muse Code accounts. Update Muse Code on the host and try again."),
                .init(id: "meta-api", name: "Meta", badge: "API key", auth: .apiKey)
            ])
        }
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

    /// Settings ▸ Codex: before it is installed, with an update, one that can't run, and each way it is signed in.
    @Test(arguments: ["missing", "old", "signed-out", "usage", "key"])
    func codexAccounts(_ state: String) async throws {
        let workspace = try PreviewWorkspace(), npm = try CodexReleaseServer()
        defer { workspace.stop(); npm.stop() }
        npm.publish("0.155.0")
        let root = workspace.dir.appendingPathComponent("harnesses"), folder = root.appendingPathComponent("codex")
        if state != "missing" {
            let version = state == "old" ? "0.140.0" : "0.154.0"
            let binary = folder.appendingPathComponent("versions/\(version)/bin/codex")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            try Data(#"{"active":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
        }
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: workspace.defaults,
                                     installer: HarnessInstaller(root: root, catalog: root, key: Data(),
                                                                 codex: .init(base: npm.base, verify: { _ in }))) { _, _ in }
        workspace.vm.settings.harnessManager = manager
        manager.refresh()
        if state != "missing" { try await eventuallyOnMain("the latest release") { manager.state("codex").available == "0.155.0" } }
        let now = Date().timeIntervalSince1970
        var chatgpt = HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Plus")
        chatgpt.usageObservedAt = now
        chatgpt.usage = [.init(name: "5-hour", usedPercent: 38, resetsAt: now + 3600),
                         .init(name: "Week", usedPercent: 16, resetsAt: now + 172800)]
        let signedOut = HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .notSignedIn)
        let noKey = HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .notSignedIn)
        let key = HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .apiKey, detail: "Saved in Shepherd")
        var old = signedOut
        old.problem = CodexDiscovery(found: .tooOld(version: "0.140.0")).unavailableReason
        let rows: [String: [HostProviderStatus]] = ["old": [old, noKey], "signed-out": [signedOut, noKey],
                                                    "usage": [chatgpt, noKey], "key": [signedOut, key]]
        try await Preview.render("settings-codex-" + state, size: CGSize(width: 740, height: AppLayout.settingsModalHeight)) {
            HarnessAccountSettings(vm: workspace.vm, engine: .codex, preview: rows[state])
                .padding(40)
                .frame(width: 740, height: AppLayout.settingsModalHeight, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
    }

    /// A harness page while its Mac can't be reached (another Mac's), or before This Mac's host answers: the accounts it
    /// listed before stay, with nothing to change them by.
    @Test(arguments: ["codex", "antigravity"], ["another-mac", "this-mac"])
    func accountsAway(_ harness: String, _ mac: String) async throws {
        let workspace = try PreviewWorkspace()
        let google = try AntigravityReleaseServer(), npm = try CodexReleaseServer()
        defer { workspace.stop(); google.stop(); npm.stop() }
        let vm = workspace.vm, codex = harness == "codex"
        npm.publish("0.154.0")
        google.publish("1.6.2")
        let cache = AccountListingCache(directory: workspace.dir.appendingPathComponent("accounts"))
        let page: ClientHostConfig.Page = codex ? .codex : .antigravity
        let rows = codex
            ? [HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Plus"),
               HostProviderStatus(id: "openai-api", name: "OpenAI", badge: "API key", auth: .notSignedIn)]
            : [HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: .signedIn, detail: "1.6.2")]
        if mac == "this-mac" {
            vm.connectLocalHost(socket: workspace.dir.appendingPathComponent("none.sock").path)
            cache.save([page.rawValue: rows], for: RemoteHostStore.thisMacListing)
            // Shepherd's installed copy, read from disk.
            let root = workspace.dir.appendingPathComponent("harnesses"), folder = root.appendingPathComponent(harness)
            let version = codex ? "0.154.0" : "1.6.2", tree = folder.appendingPathComponent("versions/\(version)")
            if codex {
                let binary = tree.appendingPathComponent("bin/codex")
                try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n".utf8).write(to: binary)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            } else {
                _ = try StubAgy(in: tree, version: version)
            }
            try Data(#"{"active":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
            let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: workspace.defaults,
                                         installer: HarnessInstaller(root: root, catalog: root, key: Data(),
                                                                     antigravity: .init(base: google.base, verify: { _ in }),
                                                                     codex: .init(base: npm.base, verify: { _ in }))) { _, _ in }
            vm.settings.harnessManager = manager
            manager.refresh()
            try await eventuallyOnMain("the latest release") { manager.state(harness).available != nil }
        } else {
            let id = vm.remoteHosts.addHost(name: "Studio", host: "127.0.0.1", port: 9, token: "t")
            cache.save([page.rawValue: rows], for: id)
            vm.harnessSettingsHostID = id
        }
        cache.flush()
        vm.keepAccounts(in: cache)
        try await Preview.render("settings-\(harness)-away-\(mac)", size: CGSize(width: 740, height: 620)) {
            Group {
                if codex { HarnessAccountSettings(vm: vm, engine: .codex) } else { AntigravitySettings(vm: vm) }
            }
            .padding(40)
            .frame(width: 740, height: 620, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }

    /// Settings ▸ Antigravity: before it is installed, then as the installed one stands. 1.6.3 is Google's latest, on loopback.
    @Test(arguments: ["not-installed", "too-old", "signed-out", "on", "usage", "another-mac"])
    func antigravity(_ state: String) async throws {
        let workspace = try PreviewWorkspace(), google = try AntigravityReleaseServer()
        defer { workspace.stop(); google.stop() }
        google.publish("1.6.3")
        let version = state == "too-old" ? "1.4.8" : "1.6.2", root = workspace.dir.appendingPathComponent("harnesses")
        if state != "not-installed" {
            let folder = root.appendingPathComponent("antigravity"), tree = folder.appendingPathComponent("versions/\(version)")
            _ = try StubAgy(in: tree, version: version)
            try Data(#"{"active":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
        }
        let settings = workspace.vm.settings
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: workspace.defaults,
                                     installer: HarnessInstaller(root: root, catalog: root, key: Data(),
                                                                 antigravity: .init(base: google.base, verify: { _ in }))) { _, _ in }
        settings.harnessManager = manager
        manager.refresh()
        if state != "not-installed" { try await eventuallyOnMain("the latest release") { manager.state("antigravity").available == "1.6.3" } }
        let ready = state != "not-installed" && state != "too-old", another = state == "another-mac"
        let problem = ready ? nil : state == "too-old" ? "Antigravity 1.4.8 is too old. Update it to 1.6.1 or later." : AntigravityPresentation.notInstalled
        let on = state == "on" || state == "usage", now = Date().timeIntervalSince1970
        var account = HostProviderStatus(id: "google", name: "Google", badge: "Subscription",
                                         auth: on ? .signedIn : .notSignedIn, detail: ready ? "1.6.2" : nil, problem: problem)
        if state == "usage" {
            account.usageObservedAt = now
            account.usage = [.init(name: "Gemini models · 5-hour", usedPercent: 38, resetsAt: now + 3600),
                             .init(name: "Gemini models · Week", usedPercent: 16, resetsAt: now + 172800),
                             .init(name: "Claude and GPT models · 5-hour", usedPercent: 4, resetsAt: now + 7200),
                             .init(name: "Claude and GPT models · Week", usedPercent: 71, resetsAt: now + 259200)]
        }
        let harness = HostSettings.Harness(id: "antigravity", name: "Antigravity", note: "1.6.2", on: on, installed: ready)
        try await Preview.render("settings-antigravity-\(state)", size: CGSize(width: 740, height: 560)) {
            SettingsPage(title: another ? "Antigravity on Studio" : "Antigravity") {
                if !another { HarnessInstallationCard(manager: manager, settings: settings, id: "antigravity") }
                AntigravityCard(state: AntigravityPresentation(account: account, harness: another ? nil : harness, host: another ? "Studio" : AntigravityPresentation.thisMac),
                                installation: another ? nil : state != "not-installed")
            }
            .padding(40)
            .frame(width: 740, height: 560, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }

    /// A harness page's installation card and setup's row as an install, update or removal runs, fails and rests.
    /// A download's check holds the installer until the pictures are taken, so what queues behind it stays busy.
    @Test(arguments: ["idle", "installing", "updating", "removing", "failed"])
    func harnessInstallation(_ state: String) async throws {
        let workspace = try PreviewWorkspace(), npm = try CodexReleaseServer(), google = try AntigravityReleaseServer()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); workspace.stop(); npm.stop(); google.stop() }
        npm.publish("0.155.0", sha512: state == "failed" ? Data(count: 64) : nil)
        google.publish("1.6.3")
        let root = workspace.dir.appendingPathComponent("harnesses"), folder = root.appendingPathComponent("codex")
        if state != "installing" && state != "failed" {
            let binary = folder.appendingPathComponent("versions/0.154.0/bin/codex")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            try Data(#"{"active":"0.154.0"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
        }
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(),
                                         antigravity: .init(base: google.base, verify: { _ in gate.wait() }),
                                         codex: .init(base: npm.base, verify: { _ in gate.wait() }))
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: workspace.defaults,
                                     installer: installer) { _, _ in }
        let settings = workspace.vm.settings
        settings.harnessManager = manager
        manager.refresh()
        if state != "installing" && state != "failed" {
            try await eventuallyOnMain("the latest release") { manager.state("codex").available == "0.155.0" }
        }
        switch state {
        case "installing", "updating": manager.install("codex")
        case "removing":
            let release = try await installer.antigravityRelease()
            Task { try await installer.installAntigravity(release) }
            try await eventuallyOnMain("the installer to be held") { google.requests.contains { $0.hasSuffix(".tar.gz") } }
            manager.uninstall("codex")
        case "failed":
            manager.install("codex")
            try await eventuallyOnMain("the refusal") { manager.state("codex").error != nil }
        default: break
        }
        #expect(manager.state("codex").busy == ["installing", "updating", "removing"].contains(state))
        try await Preview.render("harness-install-\(state)", size: CGSize(width: 740, height: 260)) {
            SettingsPage(title: "Codex") { HarnessInstallationCard(manager: manager, settings: settings, id: "codex") }
                .padding(40)
                .frame(width: 740, height: 260, alignment: .topLeading)
                .background(Color.sh.bgWindow)
        }
        if ["idle", "installing", "failed"].contains(state) {
            let model = workspace.vm.onboarding
            model.begin(managedPiInstalled: false)
            while model.step < .harnesses { model.next() }
            try await Preview.render("harness-install-setup-\(state)", size: CGSize(width: 760, height: 620)) {
                OnboardingView(vm: workspace.vm)
            }
        }
    }

    /// Signing in to Antigravity: on this Mac, whose browser agy opens, then from another Mac, with the code Google shows.
    @Test(arguments: [false, true])
    func antigravitySignIn(code: Bool) async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        try await workspace.seed(workspace.server.state)
        workspace.server.onRemoteHostConfig = { _, reply in
            reply(.success(.signIn(HostSignInProgress(id: UUID(), phase: .waiting, name: "Google",
                                                      authorizationURL: "https://accounts.google.com/o/oauth2/auth?state=fixture",
                                                      prompt: code ? .init(id: "code", kind: .manualCode,
                                                                           message: "Approve Antigravity in your browser, then paste the code Google’s page shows.",
                                                                           placeholder: "Google sign-in code") : nil))))
        }
        let local = try #require(workspace.vm.localHost)
        let host = SettingsHost(id: local.id, name: "Studio", client: local.settingsClient, capabilities: local.capabilities)
        let config = ClientHostConfig()
        config.pollInterval = .seconds(60)
        await config.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .signIn), on: host)
        try #require(config.progress(on: host, page: .antigravity)?.phase == .waiting)
        try await Preview.render("settings-antigravity-signing-in-\(code ? "code" : "browser")", size: CGSize(width: 520, height: 330)) {
            HarnessLoginSheet(host: host, config: config, provider: .init(id: "google", name: "Google", badge: "Subscription", auth: .notSignedIn),
                              engine: .antigravity, remoteName: code ? "Studio" : nil)
                .environment(\.openURL, OpenURLAction { _ in .handled })
                .frame(width: 520, height: 330, alignment: .top)
                .background(Color.sh.bgWindow)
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
