import Foundation
import ShepherdProtocol

/// The slash commands Shepherd ships to every thread: pi prompt templates kept in `Extensions/shepherd-prompts/`
/// as `prompt-<name>.md` (the bundle flattens resources, so the prefix keeps the names unique), installed into
/// `<support>/shepherd-prompts/` as `<name>.md` and handed to pi by `shepherd-status.ts` (`SHEPHERD_PROMPTS_DIR`).
/// pi lists them in `get_commands` like any template, so they reach the `/` menu on the Mac, iPhone and iPad
/// through the thread's one command list. Adding a command is its file and its name in `names`.
public enum ShippedPrompts {
    /// Each shipped command, by the name typed after `/`.
    static let names = ["issue"]

    /// `{{SHEPHERD_APP}}`, `{{SHEPHERD_VERSION}}` and `{{SHEPHERD_BUILD}}` in a template become the
    /// installing host's name, version and build, which a model has no reliable way to read itself.
    static func filled(_ text: String, info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let values = [
            "{{SHEPHERD_APP}}": info?["CFBundleName"] as? String ?? "Shepherd",
            "{{SHEPHERD_VERSION}}": info?["CFBundleShortVersionString"] as? String ?? "unknown",
            "{{SHEPHERD_BUILD}}": info?["CFBundleVersion"] as? String ?? "unknown",
        ]
        return values.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }

    /// `<support>/shepherd-prompts/` with every shipped command, each rewritten when it differs. A command a
    /// later build stops shipping is removed, so pi never lists one this build doesn't have.
    public static func installedDirectory(in support: URL = ShepherdPaths.supportDirectory(),
                                          info: [String: Any]? = Bundle.main.infoDictionary) throws -> String {
        let directory = support.appendingPathComponent("shepherd-prompts", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in names {
            let url = directory.appendingPathComponent("\(name).md")
            let bytes = Data(filled(EmbeddedExtensions.source("shepherd-prompts/prompt-\(name).md"), info: info).utf8)
            if (try? Data(contentsOf: url)) != bytes { try bytes.write(to: url, options: .atomic) }
        }
        let shipped = Set(names.map { "\($0).md" })
        for file in try files.contentsOfDirectory(atPath: directory.path) where file.hasSuffix(".md") && !shipped.contains(file) {
            try files.removeItem(at: directory.appendingPathComponent(file))
        }
        return directory.path
    }
}
