import AppKit
import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Choose Space… and Choose Model… over the New thread page, as the menu bar answers them (each
/// scenario in its own process): the chord, default or rebound in Settings ▸ Keyboard, opens the
/// page's place menu or model picker with its search holding the keyboard. Nothing is posted to
/// the window; the key event goes to a menu built like the app's.
@Suite("New thread picker shortcuts", .integrationTimeLimit)
struct NewThreadPickerShortcutTests {
    @Test(arguments: [false, true])
    func chordsOpenThePagesPickers(rebound: Bool) async {
        await #expect(processExitsWith: .success) { [rebound = rebound as Bool] in
            await recordingErrors { try await Self.pressing(rebound: rebound) }
        }
    }

    @MainActor final class Target: NSObject {
        let vm: ShepherdViewModel
        init(_ vm: ShepherdViewModel) { self.vm = vm }
        @objc func chooseSpace() { vm.chooseNewThreadSpace() }
        @objc func chooseModel() { vm.chooseModel() }
    }

    @MainActor
    static func pressing(rebound: Bool) async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let keys = app.keybindings
        if rebound {
            #expect(keys.assign(KeyChord(key: "e", command: true, option: true), to: .chooseSpace) == nil)
            #expect(keys.assign(KeyChord(key: "y", command: true, option: true), to: .modelPicker) == nil)
        }
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: []))
        vm.openNewThread()
        try await eventuallyOnMain("the model capabilities to load") { !vm.newThread.loadingDefaults && vm.newThread.place?.host == nil }
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), NewThreadPage(vm: vm, chrome: PageHeaderChrome()))
        defer { window.close() }
        func focusedSearch() -> Bool {
            window.layout()
            return (window.window.firstResponder as? NSTextView)?.isFieldEditor == true
                && !(window.window.firstResponder is ComposerTextField.Editor)
        }
        try await eventuallyOnMain("the prompt to take the keyboard") {
            window.layout()
            return window.window.firstResponder is ComposerTextField.Editor
        }

        let menu = NSMenu(title: "Menu"), target = Target(vm)
        func item(_ action: ShortcutAction, _ selector: Selector) -> KeyChord {
            let chord = keys.chord(for: action)
            let item = menu.addItem(withTitle: action.title, action: selector, keyEquivalent: chord.key)
            item.keyEquivalentModifierMask = chord.modifierFlags
            item.target = target
            item.isEnabled = MenuState.Snapshot(vm).showsNewThread
            return chord
        }
        let spaceChord = item(.chooseSpace, #selector(Target.chooseSpace))
        let modelChord = item(.modelPicker, #selector(Target.chooseModel))
        #expect(spaceChord == (rebound ? KeyChord(key: "e", command: true, option: true) : KeyChord(key: "p", command: true, option: true)))
        #expect(menu.items.allSatisfy { $0.isEnabled }, "the New thread page enables both items")
        func press(_ chord: KeyChord) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: chord.modifierFlags,
                timestamp: 1, windowNumber: window.window.windowNumber, context: nil, characters: chord.key,
                charactersIgnoringModifiers: chord.key, isARepeat: false, keyCode: 0))
            return menu.performKeyEquivalent(with: event)
        }
        func shows(_ label: String) -> Bool { window.elements().contains { $0.label == label } }

        let spaceAnswered = try press(spaceChord)
        #expect(spaceAnswered)
        try await eventuallyOnMain("Search spaces to take the keyboard") { focusedSearch() && shows("Search spaces") }
        let modelAnswered = try press(modelChord)
        #expect(modelAnswered)
        try await eventuallyOnMain("Search models to take the keyboard") { focusedSearch() && shows("Search models") && !shows("Search spaces") }
    }
}
