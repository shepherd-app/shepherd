import AppKit
import UniformTypeIdentifiers

/// Opens a local file in the editor chosen in Settings ▸ Advanced (a bundle identifier), else the
/// file's default app, else TextEdit (a file with no default app still opens somewhere). With no editor chosen, a file its default app
/// would run is never handed to it: a script or launcher opens in a text editor (its default app, when that is one), and an app or
/// jar is shown in Finder.
public enum EditorOpener {
    /// What a file with no chosen editor does.
    enum Handling: Equatable { case defaultApp, textEditor, reveal }

    /// By content type, not the executable bit: a checkout can mark an image or a Markdown file executable.
    static func handling(of type: UTType?) -> Handling {
        guard let type else { return .defaultApp }
        // A jar runs (JavaLauncher) and is not text to read.
        let shown: [UTType] = [.application] + [UTType("com.sun.java-archive")].compactMap { $0 }
        if shown.contains(where: { type.conforms(to: $0) }) { return .reveal }
        let runs: [UTType] = [.unixExecutable, .shellScript, .internetLocation]
            + ["com.apple.terminal.settings", "com.sun.java-web-start"].compactMap { UTType($0) }
        return runs.contains { type.conforms(to: $0) } ? .textEditor : .defaultApp
    }

    /// A script keeps its default app when that app is a text editor, which reads it: Xcode, not Terminal.
    static func keepsDefaultApp(_ handling: Handling, info: [String: Any]?) -> Bool {
        handling == .defaultApp || handling == .textEditor && isTextEditor(info)
    }

    /// A link to a script is the script it points at.
    private static func handling(at url: URL) -> Handling {
        handling(of: (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]))?.contentType)
    }

    @MainActor private static func chosen(_ editor: String?) -> URL? {
        editor.flatMap { $0.isEmpty ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    /// The app that opens `url`: `editor` when it is installed, else the system's choice, except for a file that choice would run.
    @MainActor public static func application(for url: URL, editor: String?) -> URL? {
        if let app = chosen(editor) { return app }
        let workspace = NSWorkspace.shared
        let how = handling(at: url)
        let app: URL?
        if how == .reveal {
            app = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder")
        } else {
            let own = workspace.urlForApplication(toOpen: url)
            let info = own.flatMap { Bundle(url: $0)?.infoDictionary }
            app = keepsDefaultApp(how, info: info) ? own : workspace.urlForApplication(toOpen: UTType.plainText)
        }
        return app ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
    }

    @MainActor public static func open(_ url: URL, editor: String?) async throws {
        if chosen(editor) == nil, handling(at: url) == .reveal {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        guard let app = application(for: url, editor: editor) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
        }
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Installed text editors, by display name (Settings' list, Open With). Launch Services offers every app that can open text, so
    /// this keeps those that declare themselves an Editor of plain text or source (not a browser, a spreadsheet's CSV, or a notes app
    /// that only views it), installed in an Applications folder (not a test runner's Chrome or a tool's bundled copy).
    @MainActor public static func installedEditors() -> [URL] {
        let workspace = NSWorkspace.shared
        let apps = Set(workspace.urlsForApplications(toOpen: .plainText) + workspace.urlsForApplications(toOpen: .sourceCode))
        return sorted(apps.filter { app in isInstalled(app) && isTextEditor(Bundle(url: app)?.infoDictionary) })
    }

    /// Every installed app that opens `url` (a Markdown viewer as well as an editor), and every text editor (a code file whose
    /// type no editor declares, `.tsx`, still lists them), by display name, one per bundle identifier.
    @MainActor public static func applications(toOpen url: URL) -> [URL] {
        var seen = Set<String>()
        let apps = (NSWorkspace.shared.urlsForApplications(toOpen: url).filter(isInstalled) + installedEditors()).filter { app in
            guard let id = Bundle(url: app)?.bundleIdentifier else { return false }
            return seen.insert(id).inserted
        }
        return sorted(apps)
    }

    /// In an Applications folder: not a test runner's Chrome or a tool's bundled copy.
    private static func isInstalled(_ app: URL) -> Bool {
        ["/Applications/", "/System/Applications/", NSHomeDirectory() + "/Applications/"].contains { app.path.hasPrefix($0) }
    }

    private static func sorted(_ apps: some Sequence<URL>) -> [URL] {
        apps.sorted { name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending }
    }

    /// Whether an app's Info.plist claims the Editor role for plain text or source code (or `.txt`), not only for CSV or TSV.
    public static func isTextEditor(_ info: [String: Any]?) -> Bool {
        let text: Set<String> = ["public.plain-text", "public.text", "public.utf8-plain-text", "public.source-code"]
        let tables: Set<String> = ["public.comma-separated-values-text", "public.tab-separated-values-text"]
        let types = info?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return types.contains { type in
            guard type["CFBundleTypeRole"] as? String == "Editor" else { return false }
            let contents = Set(type["LSItemContentTypes"] as? [String] ?? [])
            return (!contents.isDisjoint(with: text) && contents.isDisjoint(with: tables))
                || (type["CFBundleTypeExtensions"] as? [String] ?? []).contains("txt")
        }
    }

    /// "Zed", not "Zed.app".
    public static func name(of app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }
}
