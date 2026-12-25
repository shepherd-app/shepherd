import AppKit
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@MainActor @Suite(.serialized)
struct ManagedOnboardingFlowTests {
    @Test func bundledEnginesStayBuiltInAndMuseIsOptIn() throws {
        let app = try AppHarness()
        defer { app.stop() }
        let root = app.dir.appendingPathComponent("harnesses")
        func manager() -> HarnessManager {
            HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true,
                           defaults: app.defaults) { _, _ in }
        }
        let fresh = manager()
        app.settings.harnessManager = fresh
        #expect(!fresh.checksMuseUpdates)
        #expect(["muse", "codex", "antigravity"].allSatisfy(fresh.canInstall))
        #expect(!fresh.managesPi && !fresh.manages("kestrel"))
        #expect(app.settings.harnessRows.map(\.id) == ["pi", "antigravity", "claude", "codex", "kestrel", "muse"])
        #expect(app.settings.harnessRows.map(\.on) == [true, false, false, false, false, false])
        #expect(fresh.preferred(in: ["pi"]) == "pi")
        app.settings.harnesses = ["pi": false, "kestrel": true, "muse": true]
        #expect(app.settings.harnessRows.map(\.on) == [false, false, false, false, true, false])

        let installation = root.appendingPathComponent("muse")
        let helpers = installation.appendingPathComponent("versions/1.0.0-R100.1/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let binary = helpers.appendingPathComponent("muse")
        try Data("fixture".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: installation.appendingPathComponent("current.json"))
        let installed = manager()
        app.settings.harnessManager = installed
        #expect(installed.checksMuseUpdates)
        #expect(app.settings.harnessRows.map(\.on) == [false, false, false, false, true, true])
        #expect(installed.preferred(in: ["pi", "muse"]) == "muse")
        #expect(MuseAccounts.supportsApp("com.bailycase.shepherd.nightly"))
        #expect(MuseAccounts.supportsApp("com.bailycase.shepherd"))
        #expect(!MuseAccounts.supportsApp(nil))
        #expect(!MuseAccounts.supportsApp("com.bailycase.shepherd.tests"))
    }

    /// Setup's Install, then Settings' Update, Roll back and Uninstall, against the maker's layout on loopback.
    @Test(arguments: [("antigravity", "Antigravity", ["1.6.2", "1.6.3", "1.6.4"]), ("codex", "Codex", ["0.154.0", "0.155.0", "0.156.0"])])
    func aHarnessIsInstalledFromSetupThenUpdatedRolledBackAndRemoved(id: String, name: String, versions: [String]) async throws {
        let app = try AppHarness(), google = try AntigravityReleaseServer(), npm = try CodexReleaseServer()
        defer { app.stop(); google.stop(); npm.stop() }
        func publish(_ version: String, altered: Bool = false) {
            if id == "codex" { npm.publish(version, sha512: altered ? Data(count: 64) : nil) }
            else { google.publish(version, sha512: altered ? String(repeating: "0", count: 128) : nil) }
        }
        let (first, second, third) = (versions[0], versions[1], versions[2])
        publish(first)
        let vm = try await app.start()
        let root = app.dir.appendingPathComponent("harnesses")
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(), antigravity: .init(base: google.base, verify: { _ in }),
                                         codex: .init(base: npm.base, verify: { _ in }))
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: app.defaults,
                                     installer: installer) { id, enabled in
            if let enabled { app.settings.harnesses[id] = enabled }
        }
        app.settings.harnessManager = manager
        func isOn() -> Bool? { app.settings.harnessRows.first { $0.id == id }?.on }
        AccessibilityNode.enable()
        vm.onboarding.begin(managedPiInstalled: false)
        let window = OffscreenWindow(size: CGSize(width: 760, height: 720), OnboardingView(vm: vm))
        defer { window.close() }
        try window.press("Get started")
        try await eventuallyOnMain("install action") { window.element("Install \(name)") != nil }
        #expect((google.requests + npm.requests).isEmpty && isOn() == false, "nothing asks its maker before the click")
        // The harness's Settings page, which offers the same install.
        let card = OffscreenWindow(size: CGSize(width: 740, height: 260),
                                   HarnessInstallationCard(manager: manager, settings: app.settings, id: id))
        defer { card.close() }
        #expect(card.element("Install \(name)") != nil)
        try window.press("Install \(name)")
        // Read before the install's task has run: the button has given way to what it is doing.
        #expect(manager.state(id).activity == .installing)
        for shown in [window, card] {
            shown.layout()
            #expect(shown.element("Install \(name)") == nil)
            #expect(shown.elements().contains { [$0.label, $0.value].contains("Installing \(name)…") })
        }
        try await eventuallyOnMain("\(name) installed", timeout: .seconds(30)) {
            window.layout()
            return manager.state(id).version == first && vm.onboarding.signInHarness == id
        }
        #expect(isOn() == true && manager.installOrder == [id])

        publish(second)
        manager.refresh()
        try await eventuallyOnMain("the update offered") { manager.state(id).available == second }
        #expect(manager.state(id).version == first, "an update stays a click")
        manager.install(id)
        #expect(manager.state(id).activity == .updating)
        try await eventuallyOnMain("updated") { manager.state(id).version == second && !manager.state(id).busy }
        #expect(manager.state(id).previous == first)
        manager.rollback(id)
        #expect(manager.state(id).activity == .rollingBack)
        try await eventuallyOnMain("rolled back") { manager.state(id).version == first && !manager.state(id).busy }

        publish(third, altered: true)
        manager.install(id)
        try await eventuallyOnMain("refused") { manager.state(id).error != nil }
        #expect(manager.state(id).version == first && isOn() == true)
        manager.uninstall(id)
        #expect(manager.state(id).activity == .removing)
        try await eventuallyOnMain("removed") { manager.state(id).version == nil && !manager.state(id).busy }
        #expect(isOn() == false && manager.canInstall(id) && manager.installOrder.isEmpty)
    }

    /// Setup's sign-in runs agy's own, and the step follows it without being asked to look again.
    @Test func antigravitySignInStepSignsInByItself() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let root = app.dir.appendingPathComponent("harnesses")
        let agy = try StubAgy(installedIn: root, signedIn: false)
        let vm = try await app.start(), pi = app.server.pi
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root),
                                             loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in })
        let store = AntigravityAccountStore(account: AntigravityAccount(discovery: discovery, catalog: AntigravityModelCache()))
        HostStores(mcp: vm.mcp, subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: vm.piAuth, yourPi: vm.yourPi,
                   remoteSignIns: RemoteSignIns(), antigravity: store).serve(on: app.server)
        AccessibilityNode.enable()
        vm.onboarding.begin(managedPiInstalled: false)
        vm.onboarding.selectHarness("antigravity")
        while vm.onboarding.step < .signIn { vm.onboarding.next() }
        let window = OffscreenWindow(size: CGSize(width: 760, height: 520), OnboardingView(vm: vm))
        defer { window.close() }
        try await eventuallyOnMain("the step to say it is not signed in") {
            window.element("Sign in with Google") != nil && window.element("Check again") == nil
        }

        let host = try #require(vm.localHost)
        let settings = SettingsHost(id: host.id, name: "This Mac", client: host.settingsClient, capabilities: host.capabilities)
        await vm.harnessAccountConfig.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .signInInBrowser), on: settings)
        try agy.script(signedIn: true)
        try await eventuallyOnMain("the step to say it is signed in") {
            window.elements().contains { [$0.label, $0.value].contains("Signed in") } && window.element("Sign in with Google") == nil
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_TEST_CATALOG_KEY_FILE"] != nil))
    func firstInstalledHarnessOwnsSignInAndSurvivesReopen() async throws {
        let env = ProcessInfo.processInfo.environment
        let catalog = try #require(env["SHEPHERD_TEST_CATALOG"].flatMap(URL.init(string:)))
        let key = try Data(contentsOf: URL(fileURLWithPath: #require(env["SHEPHERD_TEST_CATALOG_KEY_FILE"])))
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let root = app.dir.appendingPathComponent("harnesses")
        func makeManager() -> HarnessManager {
            HarnessManager(root: root, catalog: catalog, key: key, defaults: app.defaults) { id, enabled in
                if let enabled { app.settings.harnesses[id] = enabled }
            }
        }
        let manager = makeManager()
        app.settings.harnessManager = manager
        manager.refresh()
        try await eventuallyOnMain("catalog") { manager.state("kestrel").available != nil }
        AccessibilityNode.enable()
        vm.onboarding.begin(managedPiInstalled: false)
        let window = OffscreenWindow(size: CGSize(width: 760, height: 520), OnboardingView(vm: vm))
        defer { window.close() }
        try window.press("Get started")
        try await eventuallyOnMain("install action") { window.element("Install Kestrel") != nil }
        try window.press("Install Kestrel")
        try await eventuallyOnMain("Kestrel installed", timeout: .seconds(30)) {
            window.layout()
            return manager.state("kestrel").version != nil && vm.onboarding.signInHarness == "kestrel"
        }
        #expect(vm.harnessesOn.map(\.id.rawValue) == ["kestrel"])
        try window.press("Continue")
        try await eventuallyOnMain("Kestrel sign-in step") { vm.onboarding.step == .signIn }
        #expect(vm.onboarding.signInHarness == "kestrel")
        try window.press("Back")
        try await eventuallyOnMain("second install action") { window.element("Install Pi") != nil }
        try window.press("Install Pi")
        try await eventuallyOnMain("Pi installed", timeout: .seconds(30)) { manager.state("pi").version != nil }
        #expect(makeManager().preferred(in: ["pi", "kestrel"]) == "kestrel")
        try window.press("Continue")
        #expect(vm.onboarding.signInHarness == "kestrel")
        manager.uninstall("kestrel")
        try await eventuallyOnMain("remaining installation selected") {
            window.layout()
            return vm.onboarding.signInHarness == "pi"
        }
        #expect(vm.harnessesOn.map(\.id.rawValue) == ["pi"])
    }

    /// A row low in setup's list: its refused download says why on screen, not under the list's fold.
    @Test func aRefusedInstallLowInSetupsListIsScrolledIntoView() async throws {
        let app = try AppHarness(), npm = try CodexReleaseServer()
        defer { app.stop(); npm.stop() }
        npm.publish("0.155.0", sha512: Data(count: 64))
        let vm = try await app.start()
        let root = app.dir.appendingPathComponent("harnesses")
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(), codex: .init(base: npm.base, verify: { _ in }))
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: app.defaults,
                                     installer: installer) { _, _ in }
        app.settings.harnessManager = manager
        AccessibilityNode.enable()
        vm.onboarding.begin(managedPiInstalled: false)
        let window = OffscreenWindow(size: CGSize(width: 760, height: 520), OnboardingView(vm: vm))
        defer { window.close() }
        try window.press("Get started")
        try await eventuallyOnMain("install action") { window.element("Install Codex") != nil }
        let list = try #require(Self.scrollView(in: window.host))
        let top = list.contentView.bounds.minY
        try window.press("Install Codex")
        try await eventuallyOnMain("the list to show the refusal", timeout: .seconds(30)) {
            window.layout()
            return manager.state("codex").error != nil && list.contentView.bounds.minY != top
        }
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        view as? NSScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
