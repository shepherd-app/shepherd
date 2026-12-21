import AppKit
import Foundation
import ShepherdSessions
import ShepherdRemote
import ShepherdProtocol
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Sign-in's Add a provider scrolls Settings ▸ Pi down to its Extensions, not left at the top of the page.
@Suite("Settings links into another page", .integrationTimeLimit)
struct SettingsLinkScrollTests {
    @Test func settingsSwitchesFromModelsToKestrelAndOpensOnlyTheFixtureBrowser() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.kestrelLogin() }
        }
    }

    @MainActor private static func kestrelLogin() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let pi = app.server.pi
        let memory = InMemorySecretStore()
        let login = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: { nil }, start: { answers, open in
            guard await open(URL(string: "https://example.invalid/authorize")!) else { throw CancellationError() }
            for await _ in answers { break }
            try Task.checkCancellation()
        }, logout: {})
        let runs = RemoteSignIns()
        let store = KestrelAccountStore(secrets: memory, logins: [login], environment: [:]) { _, _ in }
        HostStores(mcp: vm.mcp, subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: vm.piAuth,
                   yourPi: vm.yourPi, remoteSignIns: runs, kestrel: store).serve(on: app.server)
        let window = OffscreenWindow(size: CGSize(width: 980, height: 680), dark: false)
        defer { window.close() }
        vm.settingsSection = .models
        window.show(SettingsView(vm: vm))
        ListPerf.settle(window)
        try window.press("Kestrel")
        try await eventuallyOnMain("Kestrel accounts") {
            ListPerf.settle(window)
            return vm.settingsSection == .kestrel && window.element("Sign in with ChatGPT") != nil
        }

        // Mount the sheet contents directly, never order a modal window onto the user's desktop.
        let host = try #require(vm.localHost)
        let target = SettingsHost(id: host.id, name: "Studio", client: host.settingsClient, capabilities: host.capabilities)
        let config = ClientHostConfig()
        config.pollInterval = .milliseconds(20)
        await config.refresh(.kestrel, on: target)
        let provider = try #require(config.kestrel[host.id]?.first)
        window.show(HarnessLoginSheet(host: target, config: config, provider: provider)
            .environment(\.openURL, OpenURLAction { url in
                try? memory.set(url.absoluteString, for: "browser")
                return .handled
            }))
        try await eventuallyOnMain("OpenAI opened in the fixture browser") {
            ListPerf.settle(window)
            return memory.value(for: "browser") == "https://example.invalid/authorize"
        }
        #expect(vm.piAuth.session == nil)
        window.show(EmptyView())
        try await eventuallyOnMain("dismissing the sheet cancels the host login") {
            ListPerf.settle(window)
            return runs.liveCount == 0 && store.pending.isEmpty
        }

        let id = UUID()
        app.server.onRemoteHostConfig = { request, reply in
            switch request {
            case .providerSignIn("fixture", .oauth, _), .signIn(_, .poll):
                reply(.success(.signIn(HostSignInProgress(id: id, phase: .waiting, name: "Fixture", authorizationURL: "file:///not-a-login"))))
            default: reply(.failure(RemoteCreateAgentError("Unexpected request")))
            }
        }
        let piProvider = HostProviderStatus(id: "fixture", name: "Fixture", badge: "Subscription", auth: .notSignedIn)
        window.show(HarnessLoginSheet(host: target, config: config, provider: piProvider, engine: .pi, remoteName: "Studio")
            .environment(\.openURL, OpenURLAction { _ in
                try? memory.set("unexpected", for: "browser")
                return .handled
            }))
        try await eventuallyOnMain("the remote Pi sheet to reject non-browser URLs") {
            ListPerf.settle(window)
            return window.element("Try again") != nil && config.progress(on: target, page: .providers)?.id == id
        }
        #expect(memory.value(for: "browser") == "https://example.invalid/authorize")
        #expect(config.progress(on: target, page: .kestrel) == nil)
    }

    @Test func addAProviderScrollsPiToExtensions() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.addAProvider() }
        }
    }

    @MainActor private static func addAProvider() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        vm.settingsSection = .pi
        // Short enough that Extensions starts below the fold of Pi.
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 500), dark: false)
        defer { window.close() }
        window.show(SettingsView(vm: vm))
        ListPerf.settle(window)

        try window.press("Add a provider")

        try await eventuallyOnMain("Pi scrolls to Extensions") {
            ListPerf.settle(window)
            let offset = scrollViews(window.host).map(\.contentView.bounds.origin.y).max() ?? 0
            return vm.settingsSection == .pi && vm.settingsScrollTarget == nil && offset > 0
        }
    }

    /// Sign-in's Show the extension scrolls Pi to that extension's row. The row draws only once the page has read
    /// the extension list, after Pi appears, so the scroll waits for it.
    @Test func showTheExtensionScrollsToItsRowOnceTheListLoads() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.showTheExtension() }
        }
    }

    @MainActor private static func showTheExtension() async throws {
        let dir = try makeScratchDirectory("settings-link")
        defer { try? FileManager.default.removeItem(at: dir) }
        let user = dir.appendingPathComponent("user", isDirectory: true)
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        let pi = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("support/pi", isDirectory: true),
                         userHome: user.path)
        let source = dir.appendingPathComponent("acme-login.ts")
        try Data("export default pi => {};\n".utf8).write(to: source)
        let copy = try pi.importedState().addExtension(from: source)
        AccessibilityNode.enable()
        let app = try AppHarness(pi: pi)
        defer { app.stop() }
        let vm = try await app.start()
        vm.settingsSection = .pi
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 500), dark: false)
        defer { window.close() }
        window.show(SettingsView(vm: vm))
        ListPerf.settle(window)

        // What Sign-in's Show the extension does (`SettingsView`'s `openExtension`), from the top of another page.
        vm.settingsSection = .models
        ListPerf.settle(window)
        vm.settingsSection = .pi
        vm.settingsScrollTarget = ExtensionsSettingsGroup.rowScrollID(copy.destination)

        try await eventuallyOnMain("Pi scrolls to the extension") {
            ListPerf.settle(window)
            let offset = scrollViews(window.host).map(\.contentView.bounds.origin.y).max() ?? 0
            return vm.yourPi.survey?.extensions.isEmpty == false && vm.settingsScrollTarget == nil && offset > 0
        }
    }

    @MainActor private static func scrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
}
