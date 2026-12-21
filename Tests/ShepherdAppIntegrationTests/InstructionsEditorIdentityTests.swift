import AppKit
import ShepherdProtocol
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

@Suite("Instruction editor identity", .mainActorExclusive, .integrationTimeLimit)
@MainActor
struct InstructionsEditorIdentityTests {
    @Test func piOwnsAppendSystemAndSavesOnlyItsDraft() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.editPiInstructions() }
        }
    }

    private static func editPiInstructions() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let pi = app.server.pi
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        try "Imported rule".write(to: pi.home.appendingPathComponent("APPEND_SYSTEM.md"), atomically: true, encoding: .utf8)
        let vm = try await app.start(yourPi: YourPiModel(pi: pi, survey: YourPiSurvey()), piAuth: PiAuthStore(pi: pi, providers: []))
        vm.showSettings = true
        vm.settingsSection = .instructions
        let window = OffscreenWindow(size: CGSize(width: 1100, height: 2600), dark: true, SettingsView(vm: vm))
        defer { window.close() }
        let model = vm.instructions
        try await eventuallyOnMain("instructions to load") { model.local != nil }
        window.layout()
        #expect(!window.controls().contains { $0.label == "Edit APPEND_SYSTEM.md" })
        try window.press("Edit AGENTS.md")
        model.setText("unsaved shared rule", file: .agents)
        vm.settingsSection = .pi
        window.layout()
        #expect(vm.saveMenuItem == nil)
        try window.press("Edit APPEND_SYSTEM.md")
        try await eventuallyOnMain("Pi editor") { vm.editingInstructions && model.file == .appendSystem }
        try await eventuallyOnMain("Pi import offer") { model.adoptable(.appendSystem) != nil }
        window.layout()
        try window.press("Use it here")
        #expect(model.text(.appendSystem) == "Imported rule")
        #expect(vm.saveMenuItem?.title == "Save APPEND_SYSTEM.md")
        await vm.saveSettingsFile()
        #expect(app.server.instructions.snapshot().appendSystem == "Imported rule")
        #expect(app.server.instructions.snapshot().agents.isEmpty)
        #expect(model.history().map(\.file) == [.appendSystem])
        window.layout()
        try window.press("Back to Pi")
        #expect(!model.editing && vm.settingsSection == .pi)
        vm.settingsSection = .instructions
        window.layout()
        try window.press("Edit AGENTS.md")
        #expect(vm.saveMenuItem?.title == "Save AGENTS.md")
        #expect(model.text(.agents) == "unsaved shared rule")
    }

    /// Runs in its own process: pressing Edit needs the accessibility tree, which SwiftUI draws only for an attached assistive client.
    @Test
    func switchingEqualDocumentsDoesNotCarryUndoIntoTheNewDocument() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.switchingDocuments() }
        }
    }

    static func switchingDocuments() async throws {
        AccessibilityNode.enable()
        let directory = try makeScratchDirectory("instruction-undo")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = InstructionsModel(store: InstructionsStore(directory: directory),
            remoteHosts: RemoteHostStore(defaults: ScratchDefaults(), connects: false))
        await model.refresh()
        let window = OffscreenWindow(size: CGSize(width: 1100, height: 800))
        defer { window.close() }
        window.show(InstructionsSettings(model: model))
        window.layout()
        try ControlPress.press("Edit AGENTS.md", under: window.host)
        try await eventuallyOnMain("the editor to open") { model.editing }
        window.layout()
        func editor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        let first = try #require(editor(window.host))
        _ = window.window.makeFirstResponder(first)
        let undo = try #require(first.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        first.insertText("old document", replacementRange: NSRange(location: 0, length: 0))
        undo.endUndoGrouping()
        first.breakUndoCoalescing()
        undo.beginUndoGrouping()
        first.insertText("", replacementRange: NSRange(location: 0, length: first.string.utf16.count))
        undo.endUndoGrouping()
        #expect(first.string.isEmpty)
        #expect(undo.canUndo, "the source document must have undo history for this regression to be meaningful")
        undo.undo()
        #expect(first.string == "old document")
        undo.redo()
        #expect(first.string.isEmpty)
        #expect(model.text(.agents).isEmpty)
        #expect(model.text(.appendSystem).isEmpty)
        model.file = .appendSystem
        try await eventuallyOnMain("the destination instruction file to appear") {
            window.layout()
            return editor(window.host)?.accessibilityLabel()?.contains("APPEND_SYSTEM.md") == true
        }
        let second = try #require(editor(window.host))
        #expect(model.text(.appendSystem).isEmpty)
        second.undoManager?.undo()
        #expect(second.string.isEmpty)
        #expect(model.text(.appendSystem).isEmpty)
        // A retained old editor must still write to its original document, not the selected tab.
        undo.undo()
        #expect(model.text(.agents) == "old document")
        #expect(model.text(.appendSystem).isEmpty)
        _ = window.window.makeFirstResponder(second)
        let destinationUndo = try #require(second.undoManager)
        destinationUndo.groupsByEvent = false
        destinationUndo.beginUndoGrouping()
        second.insertText("new document", replacementRange: NSRange(location: 0, length: 0))
        destinationUndo.endUndoGrouping()
        #expect(model.text(.appendSystem) == "new document")
        #expect(destinationUndo.canUndo)
        destinationUndo.undo()
        #expect(second.string.isEmpty)
        #expect(model.text(.appendSystem).isEmpty)
        destinationUndo.redo()
        #expect(model.text(.appendSystem) == "new document")
        #expect(model.text(.agents) == "old document")
    }
}
