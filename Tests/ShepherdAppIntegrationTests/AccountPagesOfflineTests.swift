import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Settings' harness pages while their Mac can't be reached: what it listed before stays, with nothing to change it by.
/// Each scenario runs in its own process for the accessibility tree (`ControlPress`).
@Suite("Account pages while a Mac is away", .integrationTimeLimit)
struct AccountPagesOfflineTests {
    @Test func anotherMacKeepsItsSavedAccounts() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors {
                for engine in [AgentEngine.codex, .antigravity] { try await Self.scenario(engine, thisMac: false) }
            }
        }
    }

    @Test func thisMacShowsItsSavedAccountsWhileItWaits() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors {
                for engine in [AgentEngine.codex, .antigravity] { try await Self.scenario(engine, thisMac: true) }
            }
        }
    }

    @MainActor private static func scenario(_ engine: AgentEngine, thisMac: Bool) async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let vm = ShepherdViewModel(
            pi: app.server.pi, settings: app.settings, keybindings: app.keybindings, themeManager: app.themeManager,
            remoteHosts: app.remoteHosts, sidebarDefaults: app.defaults, themeInstaller: { _ in },
            hooks: HooksModel(home: app.dir.appendingPathComponent("hooks-home").path, support: app.dir.appendingPathComponent("hooks-support")),
            apps: AppsModel(home: app.dir.appendingPathComponent("apps-home").path))
        let page = ClientHostConfig.Page.accounts(for: engine)
        let account = engine == .codex
            ? HostProviderStatus(id: "openai", name: "ChatGPT", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Plus")
            : HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: .notSignedIn, detail: "1.6.2")
        let cache = AccountListingCache(directory: app.dir.appendingPathComponent("accounts"))
        let id: UUID
        if thisMac {
            // Nothing is listening: This Mac's host has not connected.
            id = vm.connectLocalHost(socket: app.dir.appendingPathComponent("none.sock").path).id
            cache.save([page.rawValue: [account]], for: RemoteHostStore.thisMacListing)
        } else {
            id = app.remoteHosts.addHost(name: "Studio", host: "127.0.0.1", port: 9, token: "t")
            cache.save([page.rawValue: [account]], for: id)
            vm.harnessSettingsHostID = id
        }
        cache.flush()
        vm.keepAccounts(in: cache)
        // This Mac's pages list accounts once Shepherd's copy of the harness is installed, which is read from disk.
        let google = try AntigravityReleaseServer(), npm = try CodexReleaseServer()
        defer { google.stop(); npm.stop() }
        if thisMac {
            let root = app.dir.appendingPathComponent("harnesses"), folder = root.appendingPathComponent(engine.rawValue)
            let version = engine == .codex ? "0.154.0" : "1.6.2", tree = folder.appendingPathComponent("versions/\(version)")
            if engine == .codex {
                let binary = tree.appendingPathComponent("bin/codex")
                try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n".utf8).write(to: binary)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            } else {
                _ = try StubAgy(in: tree, version: version)
            }
            try Data(#"{"active":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
            let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: app.defaults,
                                         installer: HarnessInstaller(root: root, catalog: root, key: Data(),
                                                                     antigravity: .init(base: google.base, verify: { _ in }),
                                                                     codex: .init(base: npm.base, verify: { _ in }))) { _, _ in }
            app.settings.harnessManager = manager
            manager.refresh()
        }

        let window = OffscreenWindow(size: CGSize(width: 900, height: 700))
        defer { window.close() }
        window.host.rootView = engine == .antigravity
            ? AnyView(AntigravitySettings(vm: vm)) : AnyView(HarnessAccountSettings(vm: vm, engine: engine))
        let away = thisMac ? "Waiting for Shepherd’s background service…"
            : engine == .codex ? "Reconnect to that Mac to manage its Codex accounts." : "Reconnect to that Mac to manage Antigravity."
        let shown = engine == .codex ? "ChatGPT" : "Google"
        try await eventuallyOnMain("the page to show the saved account") {
            let said = window.elements().flatMap { [$0.label, $0.value].compactMap { $0 } }
            return said.contains(away) && said.contains { $0.hasPrefix(shown) }
        }
        let buttons = window.elements().filter { $0.role == ControlRole.button }
        #expect(!buttons.isEmpty, "\(engine.rawValue): \(window.elements().map { "\($0.role ?? "-") \($0.label ?? "") \($0.value ?? "")" })")
        #expect(buttons.allSatisfy { !$0.isEnabled }, "\(buttons.filter(\.isEnabled).compactMap(\.label))")
    }
}
