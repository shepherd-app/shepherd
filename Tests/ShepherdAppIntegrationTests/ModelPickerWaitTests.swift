import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// Each scenario runs in its own process for the accessibility tree (`ControlPress`).
@Suite("The model picker before this Mac's host answers", .integrationTimeLimit)
struct ModelPickerWaitTests {
    /// Nothing saved: the picker waits, says so only after a while, never asks for a sign-in, and fills in by itself.
    @Test func waitsThenShowsTheAnswer() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.scenario() }
        }
    }

    @MainActor private static func said(_ window: OffscreenWindow) -> String {
        window.elements().flatMap { [$0.label, $0.value].compactMap { $0 } }.joined(separator: " | ")
    }

    @MainActor private static func scenario() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let app = try AppHarness(modelCatalog: { ModelListing(models: ["fixture/late"], defaultModel: "fixture/late") })
        defer { app.stop() }
        let vm = ShepherdViewModel(
            pi: app.server.pi, settings: app.settings, keybindings: app.keybindings, themeManager: app.themeManager,
            remoteHosts: app.remoteHosts, sidebarDefaults: app.defaults, themeInstaller: { _ in },
            hooks: HooksModel(home: app.dir.appendingPathComponent("hooks-home").path, support: app.dir.appendingPathComponent("hooks-support")),
            apps: AppsModel(home: app.dir.appendingPathComponent("apps-home").path))
        let socket = app.dir.appendingPathComponent("late.sock").path
        vm.connectLocalHost(socket: socket)
        vm.openNewThread()
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
        defer { window.close() }
        window.layout()
        vm.newThread.requestPicker(.model)
        try await eventuallyOnMain("the picker to open") { said(window).contains("Search models") }
        #expect(!said(window).contains("Loading models…"))
        try await eventuallyOnMain("the picker to say it is loading", timeout: .seconds(20)) { said(window).contains("Loading models…") }
        #expect(!said(window).contains("Open Settings"))
        #expect(!said(window).contains("Sign in"))
        #expect(vm.newThread.blocker(vm) == "Loading models…")

        let services = ShepherdHost.Services(
            settings: app.settings,
            mcpStore: MCPStore(dependencies: .app(pi: app.server.pi, openURL: { _ in }, copy: { _ in })),
            notifications: AgentNotifications(activate: {}), keepsAgentsRunning: { nil })
        services.pullRequestLookup = { _ in nil }
        await services.serve(app.server, socket: socket, recovering: false)

        try await eventuallyOnMain("the host's models", timeout: .seconds(30)) { said(window).contains("fixture/late") }
        #expect(vm.newThread.model == "fixture/late")
    }
}
