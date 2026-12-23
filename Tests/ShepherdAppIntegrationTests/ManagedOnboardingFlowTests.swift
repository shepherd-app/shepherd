import AppKit
import ShepherdSessions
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
        #expect(fresh.canInstall("muse"))
        #expect(!fresh.managesPi && !fresh.manages("kestrel"))
        #expect(app.settings.harnessRows.map(\.id) == ["pi", "claude", "kestrel", "muse"])
        #expect(app.settings.harnessRows.map(\.on) == [true, false, false, false])
        #expect(fresh.preferred(in: ["pi"]) == "pi")
        app.settings.harnesses = ["pi": false, "kestrel": true, "muse": true]
        #expect(app.settings.harnessRows.map(\.on) == [false, false, true, false])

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
        #expect(app.settings.harnessRows.map(\.on) == [false, false, true, true])
        #expect(installed.preferred(in: ["pi", "muse"]) == "muse")
        #expect(MuseAccounts.supportsApp("com.bailycase.shepherd.nightly"))
        #expect(MuseAccounts.supportsApp("com.bailycase.shepherd"))
        #expect(!MuseAccounts.supportsApp(nil))
        #expect(!MuseAccounts.supportsApp("com.bailycase.shepherd.tests"))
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
}
