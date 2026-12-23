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

    @Test func theSignInSheetFollowsAgainWhenItsHostReturns() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.dropDuringSignIn() }
        }
    }

    @MainActor private static func dropDuringSignIn() async throws {
        let client = DroppingSignInClient()
        let link = SignInLink()
        let config = ClientHostConfig()
        config.pollInterval = .milliseconds(20)
        let provider = HostProviderStatus(id: "fixture", name: "Fixture", badge: "Subscription", auth: .notSignedIn)
        let window = OffscreenWindow(size: CGSize(width: 600, height: 600), dark: false)
        defer { window.close() }
        // Mounted directly, and no address is ever handed to a real browser.
        window.show(SignInFixture(link: link, client: client, config: config, provider: provider)
            .environment(\.openURL, OpenURLAction { _ in .handled }))
        let host = link.host(client)
        try await eventuallyOnMain("the sheet follows the sign-in") {
            ListPerf.settle(window)
            return client.polls > 0
        }

        // The poll fails before the Mac reads as offline, as a dropped socket does.
        client.drop()
        try await eventuallyOnMain("a poll finds the connection gone") {
            ListPerf.settle(window)
            return client.lost > 0
        }
        link.connected = false
        try await eventuallyOnMain("the sheet's parent reads the Mac as offline") {
            ListPerf.settle(window)
            return !link.rendered
        }
        #expect(config.progress(on: host, page: .providers)?.phase == .waiting)

        client.approve()
        link.connected = true
        try await eventuallyOnMain("the sign-in is followed to its end") {
            ListPerf.settle(window)
            return config.progress(on: host, page: .providers)?.phase == .done
        }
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

/// The paired Mac's link, which the sheet's parent reads its host from.
@MainActor @Observable
private final class SignInLink {
    var connected = true
    /// What the sheet's parent last drew.
    @ObservationIgnored var rendered = true
    let id = UUID()

    func host(_ client: any SettingsClient) -> SettingsHost {
        SettingsHost(id: id, name: "Studio", client: connected ? client : nil,
                     capabilities: connected ? [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability] : [])
    }
}

private struct SignInFixture: View {
    let link: SignInLink
    let client: any SettingsClient
    let config: ClientHostConfig
    let provider: HostProviderStatus

    var body: some View {
        HarnessLoginSheet(host: link.host(client), config: config, provider: provider, engine: .pi, remoteName: "Studio")
            .task(id: link.connected) { link.rendered = link.connected }
    }
}

/// A host whose link drops mid sign-in and comes back with the sign-in approved.
private final class DroppingSignInClient: SettingsClient, @unchecked Sendable {
    private let lock = NSLock()
    private let id = UUID()
    private var dropped = false
    private var approved = false
    private var counts = (polls: 0, lost: 0)

    var polls: Int { lock.withLock { counts.polls } }
    var lost: Int { lock.withLock { counts.lost } }
    func drop() { lock.withLock { dropped = true } }
    func approve() { lock.withLock { (dropped, approved) = (false, true) } }

    func skills(_ request: RemoteSkillsRequest) async throws -> RemoteSkillsResult { throw RemoteHostClientError.disconnected }
    func hostSettings(_ request: RemoteHostSettingsRequest) async throws -> HostSettings { HostSettings() }
    func instructions(_ request: RemoteInstructionsRequest) async throws -> InstructionsSnapshot { InstructionsSnapshot(directory: "~") }
    func suggestions(_ request: RemoteSuggestionsRequest) async throws -> SuggestionsSnapshot { SuggestionsSnapshot() }
    func listModels() async throws -> ModelListing { ModelListing(models: [], defaultModel: nil) }

    func hostConfig(_ request: RemoteHostConfigRequest) async throws -> RemoteHostConfigResult {
        try lock.withLock {
            if dropped {
                counts.lost += 1
                throw RemoteHostClientError.disconnected
            }
            if case .signIn(_, .poll) = request { counts.polls += 1 }
            return .signIn(HostSignInProgress(id: id, phase: approved ? .done : .waiting, name: "Fixture",
                                              authorizationURL: "https://example.invalid/authorize"))
        }
    }
}
