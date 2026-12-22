import Testing
import UniformTypeIdentifiers
@testable import ShepherdSessions

/// Settings ▸ Advanced ▸ Open files in lists text editors, not every app Launch Services says can open text.
@Suite("Editor list")
struct EditorOpenerTests {
    private func info(_ types: [[String: Any]]) -> [String: Any] { ["CFBundleDocumentTypes": types] }

    @Test func anEditorOfPlainTextOrTxtIsAnEditor() {
        // Zed, TextEdit, and an editor that names only extensions (Trae, VS Code forks).
        #expect(EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.folder", "public.plain-text"]]])))
        #expect(EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.text"]]])))
        #expect(EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["md", "txt"]]])))
    }

    @Test func aViewerASpreadsheetOrAnAppWithoutTypesIsNot() {
        // Chrome views text; Numbers edits CSV, which is plain text; Notes edits only its data.
        #expect(!EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.text"]]])))
        #expect(!EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.comma-separated-values-text", "public.plain-text"]]])))
        #expect(!EditorOpener.isTextEditor(info([["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.data"]]])))
        #expect(!EditorOpener.isTextEditor(nil))
    }

    /// With no editor chosen, a click on a file never runs it.
    @Test(arguments: ["public.unix-executable", "public.shell-script", "public.python-script", "com.apple.terminal.shell-script",
                      "com.apple.terminal.settings", "com.apple.file-internet-location", "com.apple.generic-internet-location",
                      "com.apple.web-internet-location", "com.sun.java-web-start"])
    func scriptsAndLaunchersOpenAsText(identifier: String) throws {
        #expect(EditorOpener.handling(of: try #require(UTType(identifier))) == .textEditor)
    }

    /// A source file stays in the code editor that is its default app.
    @Test func aScriptKeepsADefaultAppThatOnlyEditsIt() {
        let xcode = info([["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.source-code"]]])
        let terminal = info([["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.unix-executable"]]])
        #expect(EditorOpener.keepsDefaultApp(.textEditor, info: xcode))
        #expect(!EditorOpener.keepsDefaultApp(.textEditor, info: terminal))
        #expect(!EditorOpener.keepsDefaultApp(.textEditor, info: nil))
        #expect(EditorOpener.keepsDefaultApp(.defaultApp, info: terminal))
        #expect(!EditorOpener.keepsDefaultApp(.reveal, info: xcode))
    }

    @Test func anAppIsRevealedAndAnOrdinaryFileKeepsItsDefaultApp() throws {
        #expect(EditorOpener.handling(of: .applicationBundle) == .reveal)
        #expect(EditorOpener.handling(of: try #require(UTType("com.sun.java-archive"))) == .reveal)
        for type in [UTType.plainText, .png, .pdf, .folder, .swiftSource, .data] {
            #expect(EditorOpener.handling(of: type) == .defaultApp, "\(type.identifier)")
        }
        #expect(EditorOpener.handling(of: nil) == .defaultApp)
    }
}
