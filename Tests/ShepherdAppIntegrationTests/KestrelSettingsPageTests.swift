import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Settings ▸ Kestrel over a scratch host served as `Shepherd --host` serves it: the page follows its accounts while it is open,
/// however they change (a ChatGPT sign-in and an API key saved through another client's config), as Settings ▸ Pi follows its
/// store; and its Add an API key menu names itself. Pressed through the accessibility tree, so each scenario is its own process.
@Suite("Settings ▸ Kestrel", .integrationTimeLimit)
struct KestrelSettingsPageTests {
    @Test func aRemotePickerManagesOnlyItsHostsKestrelAccounts() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario { try await Self.remoteAccounts() }
        }
        expectScenarioCompleted(result)
    }

    @MainActor
    static func remoteAccounts() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness(), remote = try RemoteHostHarness()
        defer { app.stop(); remote.stop() }
        let vm = try await app.start()
        let other = try await remote.host.start()
        let pi = remote.host.server.pi
        let account = InMemorySecretStore()
        try account.set("remote@example.com", for: "email")
        let login = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: { account.value(for: "email") },
                                             start: { _, _ in }, logout: { account.remove("email") })
        let store = KestrelAccountStore(secrets: InMemorySecretStore(), logins: [login], environment: [:]) { _, _ in }
        HostStores(mcp: other.mcp, subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: other.piAuth,
                   yourPi: other.yourPi, remoteSignIns: RemoteSignIns(), kestrel: store).serve(on: remote.host.server)
        let localAccount = InMemorySecretStore()
        try localAccount.set("local@example.com", for: "email")
        let localLogin = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: { localAccount.value(for: "email") },
                                                  start: { _, _ in }, logout: { localAccount.remove("email") })
        let localStore = KestrelAccountStore(secrets: InMemorySecretStore(), logins: [localLogin], environment: [:]) { _, _ in }
        let localPi = app.server.pi
        HostStores(mcp: vm.mcp, subagents: { SubagentDefinitionsModel(pi: localPi) }, piAuth: vm.piAuth,
                   yourPi: vm.yourPi, remoteSignIns: RemoteSignIns(), kestrel: localStore).serve(on: app.server)
        let connection = try await remote.connect(app.remoteHosts)
        vm.modelPickerContext.openSettings(.kestrel, connection.id)
        #expect(vm.harnessSettingsHostID == connection.id)
        let window = OffscreenWindow(size: CGSize(width: AppLayout.settingsModalWidth, height: AppLayout.settingsModalHeight), dark: true)
        defer { window.close() }
        window.show(SettingsView(vm: vm))
        try await eventuallyOnMain("the remote account, not this Mac’s") { window.element("Sign out") != nil }
        let target = SettingsHost(id: connection.id, name: "Studio", client: connection.settingsClient, capabilities: connection.capabilities)
        let elsewhere = ClientHostConfig()
        let saved = await elsewhere.perform(.harnessAccount(harness: "kestrel", provider: "anthropic", action: .saveKey("fixture-key")), on: target)
        try #require(saved != nil)
        try await eventuallyOnMain("the paired Mac to hear of an account saved by another client") {
            window.layout()
            return window.element("Remove") != nil
        }
        try window.press("Sign out")
        try await eventuallyOnMain("the remote account to sign out") {
            account.value(for: "email") == nil && window.element("Sign in with ChatGPT") != nil
        }
        #expect(localAccount.value(for: "email") == "local@example.com")
        vm.showSettings = false
        #expect(vm.harnessSettingsHostID == nil)

        // Pi uses the existing provider API, not the Kestrel account route or this Mac's Pi store.
        remote.host.server.onRemoteHostInventory = { request, reply in
            guard case .providers = request else { reply(.failure(RemoteCreateAgentError("Wrong inventory"))); return }
            reply(.success(.providers([HostProviderStatus(id: "fixture", name: "Remote Pi", badge: "Subscription", auth: .signedIn)])))
        }
        remote.host.server.onRemoteHostConfig = { request, reply in
            guard case .providerSignOut("fixture") = request else { reply(.failure(RemoteCreateAgentError("Wrong account"))); return }
            reply(.success(.providers([HostProviderStatus(id: "fixture", name: "Remote Pi", badge: "Subscription", auth: .notSignedIn)])))
        }
        vm.modelPickerContext.openSettings(.pi, connection.id)
        #expect(vm.settingsSection == .pi && vm.harnessSettingsHostID == connection.id)
        try await eventuallyOnMain("Pi accounts on the other Mac") {
            window.layout()
            return window.element("Sign out") != nil && window.element("Sign in with ChatGPT") == nil
        }
        try window.press("Sign out")
        try await eventuallyOnMain("only the other Mac’s Pi account signed out") { window.element("Sign in") != nil }
        #expect(localAccount.value(for: "email") == "local@example.com")
        vm.showSettings = false
        #expect(vm.harnessSettingsHostID == nil)
    }

    @Test func thePageFollowsASignInAndAKeySavedElsewhere() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario { try await Self.following() }
        }
        expectScenarioCompleted(result)
    }

    @MainActor
    static func following() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let pi = app.server.pi
        let account = InMemorySecretStore()
        let login = KestrelAccountStore.Login(id: "openai", name: "OpenAI", status: { account.value(for: "email") }, start: { _, _ in
            try account.set("alex@example.com", for: "email")
        }, logout: { account.remove("email") })
        let store = KestrelAccountStore(secrets: InMemorySecretStore(), logins: [login], environment: [:]) { _, _ in }
        HostStores(mcp: vm.mcp, subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: vm.piAuth,
                   yourPi: vm.yourPi, remoteSignIns: RemoteSignIns(), kestrel: store).serve(on: app.server)
        vm.settings.harnesses = ["kestrel": true]
        let window = OffscreenWindow(size: CGSize(width: AppLayout.settingsModalWidth, height: AppLayout.settingsModalHeight), dark: false)
        defer { window.close() }
        vm.settingsSection = .kestrel
        window.show(SettingsView(vm: vm).environment(\.openURL, OpenURLAction { _ in .handled }))
        try await eventuallyOnMain("Kestrel's subscriptions") { window.element("Sign in with ChatGPT") != nil }

        // Add an API key's menu reads as what it does, and offers the providers with no key.
        func addKey() -> AccessibilityNode? {
            AccessibilityNode.all(under: window.host).first { [ControlRole.popUpButton, ControlRole.menuButton].contains($0.role ?? "") && $0.label == "Add an API key" }
        }
        let menu = try #require(addKey(), "Add an API key is a labelled popup: \(AccessibilityNode.all(under: window.host).filter { $0.role == ControlRole.menuButton || $0.role == ControlRole.popUpButton }.map { "\($0.role ?? "?") \($0.label ?? "nil") = \($0.value ?? "nil")" })")
        #expect(menu.isEnabled && menu.children.compactMap(\.label).contains("Anthropic"), "its providers: \(menu.children.compactMap(\.label))")

        // Another client's config, as a phone's or a second sheet's: the page's own never hears of the change.
        let host = try #require(vm.localHost)
        let elsewhere = SettingsHost(id: host.id, name: "This Mac", client: host.settingsClient, capabilities: host.capabilities)
        let other = ClientHostConfig()
        other.pollInterval = .milliseconds(20)
        await other.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn), on: elsewhere)
        await other.follow(signInOn: elsewhere, page: .kestrel)
        #expect(account.value(for: "email") == "alex@example.com")
        try await eventuallyOnMain("the open page to show the ChatGPT account") {
            window.layout()
            return window.element("Sign out") != nil && window.element("Sign in with ChatGPT") == nil
        }

        let saved = await other.perform(.harnessAccount(harness: "kestrel", provider: "anthropic", action: .saveKey("fixture-key")), on: elsewhere)
        guard case .providers(let rows)? = saved, rows.contains(where: { $0.id == "anthropic" && $0.isSignedIn }) else {
            Issue.record("the key was not saved: \(String(describing: saved)) \(other.problems)")
            return
        }
        do {
            try await eventuallyOnMain("the open page to list the saved key with Remove") {
                window.layout()
                return window.element("Remove") != nil
            }
        } catch {
            Issue.record("page controls: \(window.controls().map { $0.label ?? "?" }) revision \(vm.harnessAccountsRevision)")
            throw error
        }
    }
}
