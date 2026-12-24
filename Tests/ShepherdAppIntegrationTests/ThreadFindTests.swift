import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import TerminalSurfaceKit
import Testing
import Vision
@testable import ShepherdApp

/// ⌘F's find bar over a thread. Keys reach the off-screen window as the app hands them on: a chord to the window's
/// `performKeyEquivalent`, then to a mirror of Edit ▸ Find… (`findInThread(from:)`), as NSApplication does; plain keys through
/// the window's own `sendEvent`. Nothing is posted and no window takes the user's focus.
@Suite("Thread find", .serialized, .mainActorExclusive)
@MainActor
struct ThreadFindTests {
    static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: OffscreenWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: window.window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    static func commandF(in window: OffscreenWindow) throws -> NSEvent { try key("f", code: 3, modifiers: .command, in: window) }

    /// Edit ▸ Find…, as `EditCommands` builds it.
    @MainActor final class FindMenu: NSObject {
        let vm: ShepherdViewModel
        let window: NSWindow
        let menu = NSMenu(title: "Edit")

        init(_ vm: ShepherdViewModel, window: NSWindow) {
            self.vm = vm
            self.window = window
            super.init()
            let chord = KeybindingsStore.shared.chord(for: .findInThread)
            let item = menu.addItem(withTitle: "Find…", action: #selector(find), keyEquivalent: chord.key)
            item.keyEquivalentModifierMask = chord.modifierFlags
            item.target = self
            item.isEnabled = MenuState.Snapshot(vm).hasVisibleThread
        }

        @objc func find() { vm.findInThread(from: window.firstResponder) }

        /// The window's views first, then the menu bar.
        func press(_ event: NSEvent) -> Bool {
            window.performKeyEquivalent(with: event) || menu.performKeyEquivalent(with: event)
        }
    }

    /// The text field holding the keyboard, by its placeholder: "Find in thread" is the find bar's.
    static func focusedField(in window: OffscreenWindow) -> String? {
        guard let editor = window.window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField else { return nil }
        return field.placeholderAttributedString?.string ?? field.placeholderString ?? ""
    }

    @MainActor private struct Workspace {
        let app: AppHarness
        let vm: ShepherdViewModel
        let window: OffscreenWindow
        let menu: FindMenu

        func close() {
            window.close()
            app.stop()
        }
    }

    private static func workspace() async throws -> Workspace {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        let space = Fixture.space(path: app.dir.path)
        let info = try await app.server.createSession(params: CreateSessionParams(cwd: space.path, command: StubPi.command, runtime: .rpc))
        let agent = Fixture.agent("visible", in: space, piSession: info.id)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        vm.selectAgent(agent.agent.id)
        let window = OffscreenWindow(size: CGSize(width: 1000, height: 800), RootView(vm: vm))
        let store = vm.threadStores.store(for: agent.agent.id)
        try await eventuallyOnMain("the composer to load and take the keyboard") {
            store.ready && window.window.firstResponder is ComposerTextField.Editor
        }
        return Workspace(app: app, vm: vm, window: window, menu: FindMenu(vm, window: window.window))
    }

    @Test func commandFFromTheComposerOpensTheBarAndEscGivesTheComposerTheKeyboardBack() async throws {
        let workspace = try await Self.workspace()
        defer { workspace.close() }
        let window = workspace.window
        let composer = try #require(window.window.firstResponder as? ComposerTextField.Editor)
        composer.insertText("half written message", replacementRange: composer.selectedRange())
        composer.setSelectedRange(NSRange(location: 5, length: 0))
        let find = try Self.commandF(in: window)
        #expect(!window.window.performKeyEquivalent(with: find), "nothing in the window claims ⌘F over the composer")
        #expect(workspace.menu.press(find))
        try await eventuallyOnMain("the find field to take the keyboard") {
            window.layout()
            return Self.focusedField(in: window) == "Find in thread"
        }
        // SwiftUI routes keys to the field's handlers one main-queue turn after AppKit makes it first responder.
        await Task.yield()
        window.layout()
        window.window.sendEvent(try Self.key("\u{1b}", code: 53, in: window))
        try await eventuallyOnMain("Esc to give the composer the keyboard back") {
            window.layout()
            return window.window.firstResponder is ComposerTextField.Editor
        }
        // Esc and the bar's X give the field the keyboard the same way, which would select the whole draft.
        #expect(composer.selectedRange() == NSRange(location: 5, length: 0))
        #expect(!window.window.isKeyWindow, "local key dispatch never takes the user's focus")
    }

    @Test func aFocusedTerminalKeepsCommandF() async throws {
        let workspace = try await Self.workspace()
        defer { workspace.close() }
        let window = workspace.window
        workspace.vm.newTerminalTab()
        try await eventuallyOnMain("the terminal to take the keyboard") {
            window.layout()
            return (window.window.firstResponder as? NSView).map(TerminalSurfaceView.isSurface) == true
        }
        let surface = try #require(window.window.firstResponder as? NSView)
        let find = try Self.commandF(in: window)
        #expect(surface.performKeyEquivalent(with: find), "Ghostty takes ⌘F for its own search, before the menu")
        // Were ⌘F to reach Edit ▸ Find… anyway, the menu leaves a focused terminal alone.
        workspace.vm.findInThread(from: surface)
        for _ in 0..<5 {
            await Task.yield()
            window.layout()
        }
        #expect(window.window.firstResponder === surface, "the terminal still has the keyboard")
        #expect(Self.focusedField(in: window) == nil, "no find bar took it")
    }

    @Test func commandFInSettingsSearchesSettings() async throws {
        let workspace = try await Self.workspace()
        defer { workspace.close() }
        let window = workspace.window
        workspace.vm.showSettings = true
        let find = try Self.commandF(in: window)
        try await eventuallyOnMain("⌘F to reach Settings' search") {
            window.layout()
            _ = workspace.menu.press(find)
            return Self.focusedField(in: window) == "Search"
        }
        #expect(window.window.performKeyEquivalent(with: find), "Settings answers ⌘F before the menu")
    }
}

/// A real `ThreadView` in an off-screen window, fed pages the test controls: the newest page holds no match, and the page older
/// than it, which the thread has not loaded, holds one.
@Suite("Thread find scrolling", .serialized, .mainActorExclusive)
@MainActor
struct ThreadFindScrollTests {
    static let phrase = "Where did the marmalade go"

    static func messages(_ count: Int, prefix: String, match: Int? = nil) -> [NativeThreadMessage] {
        (0..<count).map { index in
            let user = index % 2 == 0
            let text = index == match ? phrase : user ? "Question \(prefix)\(index)"
                : Array(repeating: "Answer paragraph \(index) with enough words to wrap a line or two in the column.", count: 3).joined(separator: "\n\n")
            return NativeThreadMessage(entryID: "\(prefix)\(index)", role: user ? "user" : "assistant",
                                       blocks: [NativeThreadBlock(kind: .text, text: text)], truncated: false)
        }
    }

    @Test(.needsTextRecognition) func returnScrollsToAMatchFarUpTheThreadInAPageNotYetLoaded() async throws {
        var newest = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: false,
                                          supportedActions: ["send", "abort"], dialogsSupported: true, dialogs: [],
                                          messages: Self.messages(40, prefix: "m"), provisional: [], clipped: false)
        newest.olderCursor = "m0"
        var older = newest
        older.messages = Self.messages(40, prefix: "o", match: 4)
        older.olderCursor = nil
        var olderRequests = 0
        let request: NativeThreadStore.Request = { [newest, older] value in
            if case .snapshot(_, let before, _) = value, before != nil {
                olderRequests += 1
                return .snapshot(value: older)
            }
            if case .send(_, _, let operation, _, _, _, _, _, _) = value { return .accepted(operationID: operation) }
            return .snapshot(value: newest)
        }
        let store = NativeThreadStore()
        let commands = ThreadCommandCenter()
        let window = OffscreenWindow(size: CGSize(width: 900, height: 600), dark: false)
        window.show(ThreadView(store: store, active: true, isFocused: false, request: request, commandKey: "thread",
                               inspectSubagent: { _ in }, listModels: { .empty })
            .environment(\.threadCommands, commands))
        defer {
            store.stop()
            window.close()
        }
        try await eventuallyOnMain("the thread to load") { store.ready }
        #expect(try position(of: Self.phrase, in: window) == nil, "the match starts far above the window, in a page not loaded")

        commands.send(.find, to: "thread")
        try await eventuallyOnMain("the find field to take the keyboard") {
            window.layout()
            return ThreadFindTests.focusedField(in: window) == "Find in thread"
        }
        let editor = try #require(window.window.firstResponder as? NSTextView)
        editor.insertText("marmalade", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await eventuallyOnMain("the search to load the older page") { olderRequests == 1 && store.olderCursor == nil }
        await Task.yield()
        window.layout()
        window.window.sendEvent(try ThreadFindTests.key("\r", code: 36, in: window))
        try await eventuallyOnMain("↩ to bring the match into view", timeout: .seconds(10), poll: .milliseconds(100)) {
            (try? position(of: Self.phrase, in: window)) != nil
        }
        // The jump is animated: where the match reads once it has stopped moving.
        var top = try #require(try position(of: Self.phrase, in: window))
        var still = 0
        try await eventuallyOnMain("the jump to come to rest", timeout: .seconds(10), poll: .milliseconds(100)) {
            let now = try #require(try position(of: Self.phrase, in: window))
            still = abs(now - top) < 1 ? still + 1 : 0
            top = now
            return still >= 3
        }
        let bar = 2 * SHThreadFindMetrics.inset + SH.Height.controlL + SH.Space.s
        #expect(top > bar && top < 200, "the match's turn is at the top of the thread, below the bar (at \(top), the bar ends at \(bar))")
    }

    /// Where `text` reads in the window, from the top, by OCR: independent of the lazy stack's height estimates.
    private func position(of text: String, in window: OffscreenWindow) throws -> CGFloat? {
        window.layout()
        let host = window.host
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try #require(bitmap.cgImage)
        let recognize = VNRecognizeTextRequest()
        try recognize.useCPUForTests()
        recognize.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([recognize])
        return recognize.results?.first { $0.topCandidates(1).first?.string.contains(text) == true }
            .map { (1 - $0.boundingBox.midY) * host.bounds.height }
    }
}
