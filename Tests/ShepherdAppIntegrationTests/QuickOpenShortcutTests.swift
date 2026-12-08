import AppKit
import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Go to (⌘P) and Jump to a Board… (⇧⌘P), as the menu bar answers them (each scenario in its own
/// process): ⌘P pressed while a thread's composer holds the keyboard opens the command palette in
/// its Go to scope, listing the thread's files and no commands; over a design ⇧⌘P opens the board
/// jump and ⌘P still opens Go to. Nothing is posted to the window: the key event goes to the window
/// first, then to a menu built like the app's View menu.
@Suite("Go to and Jump shortcuts", .integrationTimeLimit)
struct QuickOpenShortcutTests {
    @Test func commandPFromTheComposerOpensGoTo() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.fromTheComposer() }
        }
    }

    @Test func shiftCommandPOverADesignOpensJump() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.overADesign() }
        }
    }

    @MainActor final class Target: NSObject {
        let vm: ShepherdViewModel
        init(_ vm: ShepherdViewModel) { self.vm = vm }
        @objc func commandPalette() { vm.toggleCommandPalette() }
        @objc func quickOpen() { vm.toggleQuickOpen() }
        @objc func designJump() { vm.toggleDesignJump() }
    }

    /// The View menu's three palette items, with the app's chords and enablement.
    @MainActor
    static func viewMenu(_ vm: ShepherdViewModel, keys: KeybindingsStore, target: Target) -> NSMenu {
        let menu = NSMenu(title: "View")
        for (action, selector) in [(ShortcutAction.commandPalette, #selector(Target.commandPalette)),
                                   (.quickOpen, #selector(Target.quickOpen)), (.designJump, #selector(Target.designJump))] {
            let chord = keys.chord(for: action)
            // As SwiftUI's menu spells a chord: its key, and its modifiers in the mask.
            let item = menu.addItem(withTitle: action.title, action: selector, keyEquivalent: chord.key)
            item.keyEquivalentModifierMask = chord.modifierFlags
            item.target = target
            item.isEnabled = action != .designJump || MenuState.Snapshot(vm).canJumpToBoard
        }
        menu.autoenablesItems = false
        return menu
    }

    /// The window's views first, then the menu, as AppKit routes a key equivalent. The event is
    /// the one the key makes with the chord's modifiers (built, never posted): ⇧⌘P reads "p",
    /// and "P" ignoring modifiers, so ⌘P's item never answers it.
    @MainActor
    static func press(_ chord: KeyChord, in window: OffscreenWindow, menu: NSMenu) throws -> Bool {
        let keyCode: CGKeyCode = try #require(["p": 35, "k": 40][chord.key])
        #expect(!chord.option && !chord.control)
        let key = try #require(CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: keyCode, keyDown: true))
        key.flags = chord.shift ? [.maskCommand, .maskShift] : [.maskCommand]
        let event = try #require(NSEvent(cgEvent: key))
        if window.window.performKeyEquivalent(with: event) { return false }
        return menu.performKeyEquivalent(with: event)
    }

    @MainActor
    static func fromTheComposer() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let checkout = app.dir.appendingPathComponent("checkout")
        for path in ["Sources/Payments/WebhookRouter.swift", "README.md", ".git/HEAD"] {
            let url = checkout.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        let space = Fixture.space("payments", path: checkout.path)
        let info = try await app.server.createSession(params: CreateSessionParams(cwd: space.path, command: StubPi.command, runtime: .rpc))
        let agent = Fixture.agent("fix webhook retries", in: space, piSession: info.id)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        vm.selectAgent(agent.agent.id)
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), WorkspaceView(vm: vm)
            .environment(\.threadCommands, vm.threadCommands))
        defer { window.close() }
        let store = vm.threadStores.store(for: agent.agent.id)
        try await eventuallyOnMain("the composer to load and take the keyboard") {
            window.layout()
            return store.ready && window.window.firstResponder is ComposerTextField.Editor
        }

        let keys = app.keybindings, target = Target(vm)
        let menu = viewMenu(vm, keys: keys, target: target)
        #expect(keys.chord(for: .quickOpen) == KeyChord(key: "p", command: true))
        let answered = try press(keys.chord(for: .quickOpen), in: window, menu: menu)
        #expect(answered, "the composer lets ⌘P reach the menu")
        #expect(vm.showCommandPalette && vm.commandPaletteScope == .goTo)

        let palette = OffscreenWindow(size: CGSize(width: 800, height: 600), CommandPaletteView(vm: vm))
        defer { palette.close() }
        try await eventuallyOnMain("Go to to list the thread, its space and its files") {
            let labels = palette.elements().compactMap(\.label)
            return labels.contains("WebhookRouter.swift, Sources/Payments") && labels.contains("README.md")
                && labels.contains { $0.hasPrefix("fix webhook retries") } && labels.contains { $0.hasPrefix("payments") }
        }
        let elements = palette.elements()
        #expect(elements.contains { $0.label == "Go to" && $0.isSelected }, "the Go to scope is chosen")
        #expect(!elements.contains { $0.label?.hasPrefix("New thread") == true }, "Go to lists no commands")
        #expect(!elements.contains { $0.label?.hasPrefix("HEAD") == true }, "hidden folders stay out")

        // A file's row opens it in the thread's Files tab.
        try palette.press("WebhookRouter.swift, Sources/Payments")
        let file = checkout.appendingPathComponent("Sources/Payments/WebhookRouter.swift").path
        try await eventuallyOnMain("the Files tab to open the file") { vm.fileTree(for: agent.agent.id)?.selectedPath == file }
        #expect(!vm.showCommandPalette)

        // Pressed twice it opens and closes; ⌘K opens the palette in All.
        #expect(try press(keys.chord(for: .quickOpen), in: window, menu: menu))
        #expect(vm.showCommandPalette && vm.commandPaletteScope == .goTo)
        #expect(try press(keys.chord(for: .quickOpen), in: window, menu: menu))
        #expect(!vm.showCommandPalette)
        #expect(try press(keys.chord(for: .commandPalette), in: window, menu: menu))
        #expect(vm.showCommandPalette && vm.commandPaletteScope == .all)
    }

    @MainActor
    static func overADesign() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        app.settings.designToolEnabled = true
        let space = Fixture.space(path: app.dir.path)
        var drawer = Fixture.agent("Checkout", in: space)
        let design = Design(name: "Checkout", agentID: drawer.agent.id, createdAt: 1_000)
        drawer.agent.designID = design.id
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [drawer]))
        vm.designNetwork = .none
        _ = try await app.server.createDesign(design)
        try await eventuallyOnMain("the design to arrive") { !vm.state.designs.isEmpty }
        vm.selectAgent(drawer.agent.id)
        #expect(MenuState.Snapshot(vm).canJumpToBoard)

        let keys = app.keybindings, target = Target(vm)
        let menu = viewMenu(vm, keys: keys, target: target)
        let window = OffscreenWindow(size: CGSize(width: 400, height: 300))
        defer { window.close() }
        #expect(keys.chord(for: .designJump) == KeyChord(key: "p", command: true, shift: true))
        #expect(keys.display(.designJump) == "⇧⌘P", "the canvas's Jump field reads the chord from the store")
        #expect(try press(keys.chord(for: .designJump), in: window, menu: menu))
        #expect(vm.designJump?.design == design.id && !vm.showCommandPalette)
        #expect(try press(keys.chord(for: .quickOpen), in: window, menu: menu))
        #expect(vm.designJump == nil && vm.showCommandPalette && vm.commandPaletteScope == .goTo,
                "over a design ⌘P is Go to, and it takes the jump card's place")
    }
}
