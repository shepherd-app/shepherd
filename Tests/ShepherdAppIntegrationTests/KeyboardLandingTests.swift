import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
import ShepherdSidebar
@testable import TerminalSurfaceKit

/// Where the keyboard lands: ⌘/ (Focus Composer) from a terminal, and Next or Previous Needing You (⇧⌘↓, ⇧⌘↑) at a
/// thread waiting on a question. Off-screen windows that are never key; key events are built and handed to the
/// question dock's monitor or the composer's field, never posted.
@Suite("Keyboard landing", .mainActorExclusive)
@MainActor
struct KeyboardLandingTests {
    /// ⌘/ from a focused terminal: the thread takes the pane focus back and its composer's field the first responder.
    @Test func focusComposerTakesTheKeyboardFromATerminal() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let agent = try await app.liveAgent(in: space, auxiliary: 1)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        vm.selectAgent(agent.agent.id)
        let window = OffscreenWindow(size: CGSize(width: 1100, height: 700), dark: true, WorkspaceView(vm: vm))
        defer { window.close() }
        try await eventuallyOnMain("the thread to load", timeout: .seconds(60)) { vm.threadStores.store(for: agent.agent.id).ready }
        let terminal = agent.auxiliary[0].id
        vm.terminalPanels.update(.init(host: nil, tab: agent.tab.id)) { $0.shown = true }
        vm.focusedPaneID = terminal
        try await eventuallyOnMain("the terminal to take the keyboard", timeout: .seconds(30)) {
            window.layout()
            return (window.window.firstResponder as? NSView).map(TerminalFirstResponder.isSurfaceView) == true
        }

        vm.focusComposer()

        try await eventuallyOnMain("the composer's field to take the keyboard") {
            window.layout()
            return window.window.firstResponder is ComposerTextField.Editor
        }
        #expect(vm.focusedPaneID == agent.piPane.id)
    }

    /// ⇧⌘↑ walks the needing-you queue backward: from outside it to the newest, and from the oldest round to the newest.
    @Test func previousNeedingYouWalksBackAndWraps() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let agents = (0..<3).map { Fixture.agent("Waiting \($0)", in: space, order: $0, status: .blocked) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: agents))
        let queue = vm.supervisionQueues.needingYou
        try #require(queue.count == 3)
        vm.openNewThread()

        vm.openPreviousNeedingYou()
        #expect(vm.selectedSidebarRow == queue[2])
        vm.openPreviousNeedingYou()
        #expect(vm.selectedSidebarRow == queue[1])
        vm.openPreviousNeedingYou()
        #expect(vm.selectedSidebarRow == queue[0])
        vm.openPreviousNeedingYou()
        #expect(vm.selectedSidebarRow == queue[2], "wraps")
        vm.openNextNeedingYou()
        #expect(vm.selectedSidebarRow == queue[0], "and Next walks forward from there")
    }

    /// From a focused composer in one thread, ⇧⌘↓ to a thread waiting on a question: its dock has the keyboard (no text
    /// field keeps it) with option 1 picked, so ↩ answers option 1.
    @Test func arrivingByTheChordLandsInTheQuestionWithItsFirstOptionPicked() async throws {
        let workspace = try await AskingWorkspace()
        defer { workspace.close() }

        workspace.vm.openNextNeedingYou()

        let keys = try await workspace.dockWithTheKeyboard()
        try await eventuallyOnMain("the composer the chord was pressed in to let the keyboard go") {
            !(workspace.window.window.firstResponder is NSText)
        }
        #expect(keys.handle(workspace.key("↩", keyCode: 36)))
        #expect(try await workspace.answer()["value"] as? String == AskingWorkspace.firstOption)
    }

    /// ⌘1–9 (as a click or the palette) opens the thread as before: nothing is picked, so ↩ is not the dock's.
    @Test func arrivingByADigitLeavesTheQuestionUnpicked() async throws {
        let workspace = try await AskingWorkspace()
        defer { workspace.close() }
        let vm = workspace.vm
        // Needs you has no digits; a pinned thread does.
        vm.sidebarPins = SidebarPins([.local(workspace.asker.agent.id)])
        let digit = try #require(vm.sidebarShortcutRows.firstIndex { $0.id == .local(workspace.asker.agent.id) }) + 1

        vm.selectAgentDigit(digit)

        let keys = try await workspace.dockWithTheKeyboard()
        #expect(keys.handle(workspace.key("↩", keyCode: 36)) == false, "nothing picked")
        #expect(!vm.threadStores.input(for: workspace.asker.agent.id).landsInQuestion)
        #expect(workspace.answers.isEmpty)
    }

    /// A landed dock (option 1 picked) on screen beside a composer the person then focuses: ↩ is the composer's, and sends.
    @Test func aFocusedComposerKeepsReturnBesideALandedQuestion() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let writerLog = app.dir.appendingPathComponent("writer.log"), askerLog = app.dir.appendingPathComponent("asker.log")
        let writer = try await app.liveAgent("writer", in: space, order: 0, log: writerLog)
        let asker = try await app.liveAgent("asker", in: space, order: 1, log: askerLog)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [writer, asker]))
        let server = app.server
        func thread(_ fixture: AgentFixture) -> ThreadView {
            let id = fixture.agent.id
            return ThreadView(store: vm.threadStores.store(for: id), active: true, isFocused: true,
                              request: { try await server.nativeThread(agentID: id, request: $0) },
                              commandKey: "landing-\(fixture.agent.name)", retainedInput: vm.threadStores.input(for: id))
        }
        let writerStore = vm.threadStores.store(for: writer.agent.id), askerStore = vm.threadStores.store(for: asker.agent.id)
        let window = OffscreenWindow(size: CGSize(width: 1400, height: 700), dark: true,
                                     HStack(spacing: 0) { thread(writer); thread(asker) })
        defer { window.close() }
        try await eventuallyOnMain("both threads to connect", timeout: .seconds(60)) { writerStore.ready && askerStore.ready }
        await askerStore.send(text: "ask-choice")
        try await eventuallyAsync("the question to reach the thread") {
            await askerStore.refresh()
            return !askerStore.dialogs.isEmpty
        }
        vm.threadStores.input(for: asker.agent.id).landsInQuestion = true
        var found: QuestionKeyMonitor?
        try await eventuallyOnMain("the question to land") {
            window.layout()
            found = AskingWorkspace.dockMonitor(in: window)
            return found?.watching == true && !vm.threadStores.input(for: asker.agent.id).landsInQuestion
        }
        let keys = try #require(found)

        writerStore.draft = "ship it"
        window.layout()
        let field = try #require(AskingWorkspace.field(in: window.host), "the writer's composer; the asker's question has its place")
        #expect(window.window.makeFirstResponder(field))
        var focused: ComposerTextField.Editor?
        try await eventuallyOnMain("the writer's draft in its focused field") {
            window.layout()
            focused = window.window.firstResponder as? ComposerTextField.Editor
            return focused?.string == "ship it"
        }
        let editor = try #require(focused)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.window.windowNumber, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(keys.handle(event) == false, "the focused composer keeps ↩")
        editor.keyDown(with: event)

        try await eventuallyOnMain("the composer to send") { AppHarness.prompts(in: writerLog).contains("ship it") }
        #expect(!AppHarness.prompts(in: askerLog).contains("ship it"))
        #expect(askerStore.dialogs.count == 1, "the question still waits")
    }
}

/// The workspace on two live stub pis: "writer" selected with its composer holding the keyboard, and "asker" waiting
/// on pi's three-option question (reported blocked, as pi's status extension would).
@MainActor
final class AskingWorkspace {
    let app: AppHarness
    let vm: ShepherdViewModel
    let window: OffscreenWindow
    let writer: AgentFixture
    let asker: AgentFixture
    let log: URL
    static let firstOption = "Compare first (Recommended)\nDiff them against main; nothing is overwritten."

    init() async throws {
        app = try AppHarness()
        let space = Fixture.space(path: app.dir.path)
        log = app.dir.appendingPathComponent("asker.log")
        writer = try await app.liveAgent("writer", in: space, order: 0)
        asker = try await app.liveAgent("asker", in: space, order: 1, log: log)
        vm = try await app.start(with: Fixture.state(spaces: [space], agents: [writer, asker]))
        let ready = try await app.readyThread(asker.agent.id)
        _ = try await app.server.nativeThread(agentID: asker.agent.id, request: .send(
            expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(),
            text: "ask-choice", delivery: .followUp))
        let reporter = try ExtensionClient(path: app.scratch.socketPath)
        try reporter.send(.setAgentStatus(agentID: asker.agent.id, status: .blocked))
        let server = app.server, askerID = asker.agent.id, vm = vm
        try await eventuallyOnMain("the asker to need the person") {
            server.state.agents.first { $0.id == askerID }?.status == .blocked
                && vm.supervisionQueues.needingYou.contains(.local(askerID))
        }
        vm.selectAgent(writer.agent.id)
        window = OffscreenWindow(size: CGSize(width: 1100, height: 700), dark: true, WorkspaceView(vm: vm))
        let window = window, writerStore = vm.threadStores.store(for: writer.agent.id)
        try await eventuallyOnMain("the writer's composer to take the keyboard", timeout: .seconds(60)) {
            window.layout()
            return writerStore.ready && window.window.firstResponder is ComposerTextField.Editor
        }
    }

    /// The asker's dock, once it watches the keys in this window.
    func dockWithTheKeyboard() async throws -> QuestionKeyMonitor {
        var found: QuestionKeyMonitor?
        let window = window
        try await eventuallyOnMain("the asker's question dock to take the keyboard", timeout: .seconds(30)) {
            window.layout()
            found = Self.dockMonitor(in: window)
            return found?.watching == true && found?.window === window.window
        }
        return try #require(found)
    }

    static func dockMonitor(in window: OffscreenWindow) -> QuestionKeyMonitor? {
        func find(_ view: NSView) -> QuestionKeyReader.Reader? {
            if let reader = view as? QuestionKeyReader.Reader, reader.monitor?.watching == true { return reader }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window.host)?.monitor
    }

    static func field(in view: NSView) -> ComposerTextField.Field? {
        if let field = view as? ComposerTextField.Field { return field }
        return view.subviews.lazy.compactMap(field).first
    }

    func key(_ characters: String, keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.window.windowNumber,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    /// What pi was answered with, in order.
    var answers: [[String: Any]] {
        guard let data = try? Data(contentsOf: log) else { return [] }
        return data.split(separator: UInt8(ascii: "\n"))
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            .filter { $0["type"] as? String == "extension_ui_response" }
    }

    func answer() async throws -> [String: Any] {
        try await eventuallyOnMain("pi to read the answer") { !self.answers.isEmpty }
        return answers[0]
    }

    func close() {
        window.close()
        app.stop()
    }
}
