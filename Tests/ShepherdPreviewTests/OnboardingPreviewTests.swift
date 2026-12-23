import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// First-run setup at the board size and the smallest supported window.
@Suite("Onboarding previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled))
@MainActor
struct OnboardingPreviewTests {
    @Test(arguments: OnboardingModel.Step.allCases)
    func step(_ step: OnboardingModel.Step) async throws {
        let world = try PreviewWorkspace()
        defer { world.stop() }
        let vm = world.vm
        let space = Space(name: "payments-api", path: world.dir.appendingPathComponent("payments-api").path)
        try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: true)
        try await world.seed(ShepherdState(spaces: [space], tabs: [], agents: []))
        let model = vm.onboarding
        let developer = ["payments-api", "dashboard-web", "shepherd"].enumerated().map { index, name in
            OnboardingScan.Candidate(path: "/Users/demo/Developer/\(name)", name: name, display: "~/Developer/\(name)", branch: index == 2 ? "nightly" : "main")
        }
        model.use(root: "~/Developer", candidates: developer)
        vm.fleet.found = [FoundMac(id: "mini", name: "Mac mini", version: "1.9"), FoundMac(id: "studio", name: "Mac Studio")]
        model.begin(managedPiInstalled: HarnessManager.shared.map { $0.state("pi").version != nil })
        guard model.steps.contains(step) else { return }
        while model.step < step { model.next() }
        if step == .ready { model.added(space.id) }
        try await Preview.render("onboarding-\(step)", size: CGSize(width: 1440, height: 900)) {
            OnboardingOverlay(vm: vm)
        }
        let minimum = CGSize(width: AppLayout.windowMinWidth, height: AppLayout.windowMinHeight)
        try await Preview.render("onboarding-\(step)-minimum", size: minimum) {
            OnboardingOverlay(vm: vm)
        }
    }

    /// Choosing harnesses before and after Codex and Antigravity are installed, then its sign-in before the host has looked again.
    @Test func harnesses() async throws {
        let world = try PreviewWorkspace(), google = try AntigravityReleaseServer(), npm = try CodexReleaseServer()
        defer { world.stop(); google.stop(); npm.stop() }
        google.publish("1.6.2")
        npm.publish("0.154.0")
        let root = world.dir.appendingPathComponent("harnesses"), vm = world.vm
        let manager = HarnessManager(root: root, catalog: nil, key: nil, directMuse: true, bundled: true, defaults: world.defaults,
                                     installer: HarnessInstaller(root: root, catalog: root, key: Data(),
                                                                 antigravity: .init(base: google.base, verify: { _ in }),
                                                                 codex: .init(base: npm.base, verify: { _ in }))) { _, _ in }
        vm.settings.harnessManager = manager
        let model = vm.onboarding
        model.begin(managedPiInstalled: false)
        model.next()
        func render(_ name: String) async throws {
            try await Preview.render("onboarding-\(name)", size: CGSize(width: 1440, height: 900)) { OnboardingOverlay(vm: vm) }
        }
        try await render("harnesses")
        manager.install("antigravity")
        try await eventuallyOnMain("Antigravity installed") { manager.state("antigravity").version != nil && !manager.state("antigravity").busy }
        manager.install("codex")
        try await eventuallyOnMain("Codex installed") { manager.state("codex").version != nil && !manager.state("codex").busy }
        try await render("harnesses-installed")
        model.next()
        try await render("sign-in-antigravity-checking")

        let signedOut = world.dir.appendingPathComponent("signed-out"), pi = world.server.pi
        _ = try StubAgy(installedIn: signedOut, signedIn: false)
        try await world.seed(ShepherdState())
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: signedOut),
                                             loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in })
        HostStores(mcp: vm.mcp, subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: vm.piAuth, yourPi: vm.yourPi,
                   remoteSignIns: RemoteSignIns(),
                   antigravity: AntigravityAccountStore(account: AntigravityAccount(discovery: discovery, catalog: AntigravityModelCache())))
            .serve(on: world.server)
        let local = try #require(vm.localHost)
        await vm.harnessAccountConfig.refresh(.antigravity, on: SettingsHost(id: local.id, name: "This Mac", client: local.settingsClient,
                                                                             capabilities: local.capabilities))
        try await render("sign-in-antigravity-signed-out")
    }
}
