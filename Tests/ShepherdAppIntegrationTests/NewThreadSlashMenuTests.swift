import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import Testing
@testable import ShepherdApp

/// The New thread page's slash menu, in a real window over the real model, pressed the way
/// VoiceOver presses (each scenario in its own process): "/" lists the commands this Mac's pi has
/// listed, less those Settings switched off, and a row pressed starts the thread with "/name".
/// Nothing is posted to the window.
@Suite("New thread slash menu", .integrationTimeLimit)
struct NewThreadSlashMenuTests {
    @Test func slashListsThisMacsCommandsAndARowStartsTheThread() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.listingAndChoosing() }
        }
    }

    @Test func dollarListsSkillsMidPromptAndTheSkillLeadsTheOpeningMessage() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.attachingASkill() }
        }
    }

    /// "$" after some words lists the skills (even with Settings ▸ Skills keeping them out of "/"),
    /// a row becomes an inline "/skill:" chip without starting the thread, and Send hands pi the
    /// skill first, as a thread's composer does.
    @MainActor
    static func attachingASkill() async throws {
        let app = try AppHarness()
        app.settings.defaultModel = "stub/model-a"
        defer { app.stop() }
        app.settings.skillsInSlashMenu = false
        let (vm, window) = try await page(in: app, listing: [
            NativeCommand(name: "review", description: "Review the diff", source: "prompt"),
            NativeCommand(name: "skill:debug", description: "Find the cause", source: "skill"),
        ], typing: "fix the bug $de")
        defer { window.close() }
        let draft = vm.newThread
        func row(_ prefix: String) -> String? {
            window.layout()
            return window.elements().compactMap { $0.label }.first { $0.hasPrefix(prefix) }
        }
        try await eventuallyOnMain("the skills menu to list the skill") { row("/skill:debug") != nil }
        #expect(row("/review") == nil, "$ lists skills only")

        try window.press(try #require(row("/skill:debug")))
        try await eventuallyOnMain("the skill to take the place of $de") { draft.prompt == "fix the bug /skill:debug " }
        #expect(vm.selectedAgentID == nil, "picking a skill starts nothing")

        draft.send(vm)
        try await eventuallyOnMain("the new agent to be selected", timeout: .seconds(60)) { vm.selectedAgentID != nil && !draft.starting }
        let id = try #require(vm.selectedAgentID)
        let server = app.server
        try await eventuallyAsync("pi to be sent the skill first", timeout: .seconds(60)) {
            guard case .snapshot(let snapshot)? = try? await server.nativeThread(agentID: id, request: .snapshot()) else { return false }
            return snapshot.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "/skill:debug fix the bug" } }
        }
    }

    @MainActor
    static func listingAndChoosing() async throws {
        let app = try AppHarness()
        app.settings.defaultModel = "stub/model-a"
        defer { app.stop() }
        app.settings.hiddenSlashCommands = ["release-notes"]
        let (vm, window) = try await page(in: app, listing: [
            NativeCommand(name: "release-notes", description: "Draft release notes", source: "prompt"),
            NativeCommand(name: "review", description: "Review the diff", source: "prompt"),
        ], typing: "/re")
        defer { window.close() }
        let draft = vm.newThread
        func row(_ prefix: String) -> String? {
            window.layout()
            return window.elements().compactMap { $0.label }.first { $0.hasPrefix(prefix) }
        }
        try await eventuallyOnMain("the slash menu to list the command") { row("/review") != nil }
        #expect(row("/release-notes") == nil, "a command switched off in Settings stays out")

        try window.press(try #require(row("/review")))
        try await eventuallyOnMain("the new agent to be selected", timeout: .seconds(60)) { vm.selectedAgentID != nil && !draft.starting }
        #expect(draft.prompt.isEmpty)
        let id = try #require(vm.selectedAgentID)
        let server = app.server
        try await eventuallyAsync("pi to be sent the command as the opening message", timeout: .seconds(60)) {
            guard case .snapshot(let snapshot)? = try? await server.nativeThread(agentID: id, request: .snapshot()) else { return false }
            return snapshot.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "/review" } }
        }
    }

    /// The New thread page on screen with `commands` listed and `text` typed in its field.
    @MainActor
    private static func page(in app: AppHarness, listing commands: [NativeCommand], typing text: String) async throws -> (ShepherdViewModel, OffscreenWindow) {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let vm = try await app.start(with: Fixture.state(spaces: [Fixture.space(path: app.dir.path)], agents: []))
        try await seed(app, vm, commands)
        vm.openNewThread()
        let draft = vm.newThread
        try await eventuallyOnMain("the model capabilities to load") { !draft.loadingDefaults && draft.place?.host == nil }
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), dark: true, NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
        var found: NSTextView?
        try await eventuallyOnMain("the field to take the keyboard") {
            window.layout()
            found = (window.window.firstResponder as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil }
            return found != nil
        }
        try #require(found).insertText(text, replacementRange: NSRange(location: 0, length: 0))
        return (vm, window)
    }

    /// Lists `commands` the way a thread's pi does, through the host, so the host's own settings
    /// push can't overwrite them after the test sets the catalog.
    @MainActor
    static func seed(_ app: AppHarness, _ vm: ShepherdViewModel, _ commands: [NativeCommand]) async throws {
        let server = app.server
        server.queue.async { server.mergeSlashCommands(commands) }
        try await eventuallyOnMain("the host to list the commands") { vm.slashCommands.catalog == commands }
    }
}
