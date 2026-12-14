import Foundation

/// Shepherd never reads standalone pi's home (`~/.pi/agent`) or a project's `.pi/` folder:
/// there is no "your pi" to find, import from, adopt sessions from or survey. What an earlier
/// Shepherd copied into its own pi home is Shepherd's own now (see `YourPiImport`'s state).

/// How pi names a project's session folder: `--<cwd>--`, the real path with one leading
/// separator dropped and every `/`, `\` and `:` replaced with `-` (pi: core/session-manager.js).
public enum PiSessionFolder {
    public static func name(forCwd cwd: String) -> String {
        "--\(mangled(cwd))--"
    }

    public static func mangled(_ cwd: String) -> String {
        var path = Substring(realPath(cwd))
        if let first = path.first, first == "/" || first == "\\" { path = path.dropFirst() }
        return String(path.map { "/\\:".contains($0) ? "-" : $0 })
    }

    /// The path as pi sees it: `realpath(3)`, like Node's `fs.realpathSync`. Foundation's
    /// `resolvingSymlinksInPath` is not a substitute: it maps /private/tmp back to /tmp.
    public static func realPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard let resolved = realpath(expanded, nil) else { return (expanded as NSString).standardizingPath }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
