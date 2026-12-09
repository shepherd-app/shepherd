import AppKit
import Foundation
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Sign-in's Add a provider opens Settings ▸ Tools scrolled to Extensions, not at the top of the page.
@Suite("Settings links into another page", .integrationTimeLimit)
struct SettingsLinkScrollTests {
    @Test func addAProviderScrollsToolsToExtensions() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.addAProvider() }
        }
    }

    @MainActor private static func addAProvider() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        vm.settingsSection = .models
        // Short enough that Extensions starts below the fold of Tools.
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 500), dark: false)
        defer { window.close() }
        window.show(SettingsView(vm: vm))
        ListPerf.settle(window)

        try window.press("Add a provider")

        try await eventuallyOnMain("Tools scrolls to Extensions") {
            ListPerf.settle(window)
            let offset = scrollViews(window.host).map(\.contentView.bounds.origin.y).max() ?? 0
            return vm.settingsSection == .tools && vm.settingsScrollTarget == nil && offset > 0
        }
    }

    /// Sign-in's Show the extension opens Tools at that extension's row. The row draws only once the page has read
    /// the extension list, after Tools appears, so the scroll waits for it.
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
                         yourPi: YourPiLocator(.fixed(nil)), userHome: user.path)
        let source = dir.appendingPathComponent("acme-login.ts")
        try Data("export default pi => {};\n".utf8).write(to: source)
        let copy = try pi.importedState().addExtension(from: source)
        AccessibilityNode.enable()
        let app = try AppHarness(pi: pi)
        defer { app.stop() }
        let vm = try await app.start()
        vm.settingsSection = .models
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 500), dark: false)
        defer { window.close() }
        window.show(SettingsView(vm: vm))
        ListPerf.settle(window)

        // What Sign-in's Show the extension does (`SettingsView`'s `openExtension`).
        vm.settingsSection = .tools
        vm.settingsScrollTarget = ExtensionsSettingsGroup.rowScrollID(copy.destination)

        try await eventuallyOnMain("Tools scrolls to the extension") {
            ListPerf.settle(window)
            let offset = scrollViews(window.host).map(\.contentView.bounds.origin.y).max() ?? 0
            return vm.yourPi.survey?.extensions.isEmpty == false && vm.settingsScrollTarget == nil && offset > 0
        }
    }

    @MainActor private static func scrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
}
