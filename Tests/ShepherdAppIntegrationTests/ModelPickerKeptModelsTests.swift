import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// New thread's open picker against what its Mac lists: a Mac that comes back, one that is forgotten, and a list that
/// can't be read. Each scenario runs in its own process for the accessibility tree (`ControlPress`).
@Suite("The model picker keeps up with its Mac", .integrationTimeLimit)
struct ModelPickerKeptModelsTests {
    @Test func anotherMacThatComesBackFillsTheOpenPicker() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.reconnectAndForget() }
        }
    }

    @Test func aListThatCannotBeReadKeepsTheModelsAndOffersToTryAgain() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.failedReads() }
        }
    }

    @MainActor private static func said(_ window: OffscreenWindow) -> String {
        window.elements().flatMap { [$0.label, $0.value].compactMap { $0 } }.joined(separator: " | ")
    }

    private static func listen(_ server: SessionServer, port: UInt16, token: URL) async throws {
        _ = try await RestartablePort.listen(port) { try server.startRemoteListener(port: $0, tokenURL: token) }
    }

    @MainActor private static func openPicker(_ vm: ShepherdViewModel) async throws -> OffscreenWindow {
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
        window.layout()
        vm.newThread.requestPicker(.model)
        try await eventuallyOnMain("the picker to open") { said(window).contains("Search models") }
        return window
    }

    @MainActor private static func reconnectAndForget() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let listed = Locked(["studio/one"])
        let local = try AppHarness()
        let remote = try RemoteHostHarness(modelCatalog: { ModelListing(models: listed.current, defaultModel: "studio/one") })
        defer { local.stop(); remote.stop() }
        let space = Fixture.space("maple", path: remote.host.dir.path)
        try await remote.host.start(with: Fixture.state(spaces: [space], agents: []))
        let vm = try await local.start()
        let connection = try await remote.connect(local.remoteHosts, name: "Studio")
        vm.openNewThread()
        vm.newThread.choose(host: connection.id, space: space.id, vm: vm)
        let window = try await openPicker(vm)
        defer { window.close() }
        try await eventuallyOnMain("the other Mac's models") { said(window).contains("studio/one") }

        let server = remote.host.server, token = remote.host.dir.appendingPathComponent("remote-token")
        server.stopRemoteListener()
        try await eventuallyOnMain("the Mac to drop") { connection.phase != .connected }
        listed.withValue { $0 = ["studio/one", "studio/two"] }
        try await Self.listen(server, port: remote.port, token: token)
        local.remoteHosts.reconnect(id: connection.id)
        try await eventuallyOnMain("the open picker to list the new model", timeout: .seconds(30)) { said(window).contains("studio/two") }

        // Forgotten, with the draft and its accounts page pointed at it.
        vm.settingsSection = .codex
        vm.harnessSettingsHostID = connection.id
        local.remoteHosts.removeHost(id: connection.id)
        #expect(vm.harnessSettingsHostID == nil)
        #expect(vm.newThread.place?.host == nil)
        try await eventuallyOnMain("This Mac's models") {
            vm.newThread.listing?.models == ScratchServer.standInModels.models && said(window).contains("stub/model-a")
        }
        #expect(!said(window).contains("studio/"))
        vm.newThread.prompt = "Plan a checkout"
        try await eventuallyOnMain("the draft to be sendable") { !vm.newThread.loadingDefaults }
        #expect(vm.newThread.blocker(vm) == nil, "\(vm.newThread.blocker(vm) ?? "")")
    }

    /// Kestrel that lists a model until told it can't be read.
    private final class BrokenKestrel: AgentHarness, Sendable {
        let id = AgentEngine.kestrel, name = "Kestrel", note = "Experimental"
        let broken = Locked(false)
        struct Unreadable: Error {}

        func models() throws -> ModelListing {
            if broken.current { throw Unreadable() }
            return ModelListing(models: ["acme/large"], defaultModel: "acme/large")
        }
        func listingFailed(_ error: any Error) -> Bool { true }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: ["/bin/sh", "-c", "sleep 30"], env: [:])
        }
    }

    @MainActor private static func failedReads() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let piBroken = Locked(false)
        let app = try AppHarness(modelCatalog: {
            piBroken.current ? ModelListing(models: [], defaultModel: nil, failedHarnesses: ["pi"]) : ScratchServer.standInModels
        })
        defer { app.stop() }
        app.settings.harnesses = ["pi": true, "kestrel": true]
        let kestrel = BrokenKestrel()
        app.server.harnesses[.kestrel] = kestrel
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        app.server.setHarnesses(app.settings.harnesses)
        try await eventuallyOnMain("both harnesses' models") {
            vm.remoteHosts.knownModels(hostID: nil)?.newThreadModels == ["stub/model-a", "stub/model-b", "kestrel:acme/large"]
        }

        // A host that has started again has no list of its own to fall back on.
        kestrel.broken.withValue { $0 = true }
        piBroken.withValue { $0 = true }
        app.server.invalidateHarnessModels(.kestrel)
        _ = try await vm.remoteHosts.listModels(hostID: #require(vm.localHost).id)
        // The first read gives the list from before; the host says when the ask behind it has failed.
        try await eventuallyOnMain("the failure") { vm.remoteHosts.knownModels(hostID: nil)?.failedEngines == [.pi, .kestrel] }
        let known = try #require(vm.remoteHosts.knownModels(hostID: nil))
        #expect(known.newThreadModels == ["stub/model-a", "stub/model-b", "kestrel:acme/large"])
        #expect(known.failedEngines == [.pi, .kestrel])

        vm.openNewThread()
        vm.newThread.setModel("kestrel:acme/large")
        let window = try await openPicker(vm)
        defer { window.close() }
        let failure = "Couldn't load models, Try again"
        try await eventuallyOnMain("the saved model with the failure beside it") {
            said(window).contains(failure) && said(window).contains("acme/large")
        }
        #expect(!said(window).contains("Sign in to use"))

        kestrel.broken.withValue { $0 = false }
        piBroken.withValue { $0 = false }
        try window.press(failure)
        try await eventuallyOnMain("the failure to clear", timeout: .seconds(30)) { !said(window).contains(failure) }
        #expect(said(window).contains("acme/large"))
    }
}
