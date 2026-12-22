import Darwin
import Foundation
import ShepherdCore

/// The kernel applies the same filesystem rules to pi, its coding tools and their descendants.
/// This is write confinement, not a read or network sandbox. Do not retry without the profile.
struct OrchestratorWriteScope {
    private static let credentials = """
        (deny file-read* file-write* (literal (param "AUTH")) (literal (param "BACKUP"))
              (literal (param "ACCOUNTS")) (literal (param "MODELS")) (subpath (param "MODEL_SNAPSHOTS"))
              (literal (param "MCP")) (literal (param "MCP_AUTH")) (with no-log))
        """

    private static let writerProfile = """
        (version 1)
        (allow default)
        (deny file-write* (with no-log))
        (allow file-write-data (literal "/dev/null"))
        (allow file-write* (subpath (param "SPACE")) (subpath (param "SESSION")) (subpath (param "TEMP")))
        (allow file-write* (literal (param "SETTINGS_LOCK")))
        \(credentials)
        """

    /// The kernel rules for an engineer: a writer may write its Space; a reader may not.
    static func profile(readOnly: Bool) -> String { readOnly ? readOnlyProfile : writerProfile }

    /// A read-only assignment: the same rules without the Space, and a final deny for it, since in
    /// SBPL the last matching rule wins. Nothing under the Space is writable even if another permitted
    /// path were inside it.
    private static let readOnlyProfile = """
        (version 1)
        (allow default)
        (deny file-write* (with no-log))
        (allow file-write-data (literal "/dev/null"))
        (allow file-write* (subpath (param "SESSION")) (subpath (param "TEMP")))
        (allow file-write* (literal (param "SETTINGS_LOCK")))
        \(credentials)
        (deny file-write* (subpath (param "SPACE")) (with no-log))
        """

    // A path-based sandbox cannot tell that an inode also has a name outside
    // the permitted tree. Count every link, without following symlinks.
    static func checkLinks(in folder: String, deadline: DispatchTime? = nil) throws {
        struct File: Hashable { let device: dev_t; let inode: ino_t }
        var remaining = [File: Int]()
        let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath()
        let unreadable = OrchestrationError("Cannot verify the Space's file links. Check folder access and try again.")
        guard folder.hasPrefix("/"), root.path != "/" else { throw unreadable }
        var failed = false
        guard let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [], errorHandler: { _, _ in
            failed = true
            return false
        }) else { throw unreadable }
        for case let url as URL in contents {
            if let deadline {
                try Task.checkCancellation()
                guard DispatchTime.now() < deadline else { throw unreadable }
            }
            var file = stat()
            guard lstat(url.path, &file) == 0 else { throw unreadable }
            guard file.st_mode & S_IFMT == S_IFREG, file.st_nlink > 1 else { continue }
            let key = File(device: file.st_dev, inode: file.st_ino)
            let count = (remaining[key] ?? Int(file.st_nlink)) - 1
            remaining[key] = count == 0 ? nil : count
        }
        guard !failed else { throw unreadable }
        guard remaining.isEmpty else {
            throw OrchestrationError("The Space has files hard-linked outside its folder. Use a copy without shared files.")
        }
    }

    let temporary: URL
    private let arguments: [String]

    let readOnly: Bool

    /// `readOnly` denies every write in the Space; it never falls back to the writer profile.
    init(home: PiHome, cwd: String, session: String, directoryFD: Int32?, readOnly: Bool = false,
         lead: Bool = false, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        self.readOnly = readOnly
        let space = PiHome.canonical(cwd)
        var pathInfo = stat(), pinned = stat()
        guard cwd.hasPrefix("/"), space != "/", stat(space, &pathInfo) == 0,
              let directoryFD, fstat(directoryFD, &pinned) == 0,
              pathInfo.st_dev == pinned.st_dev, pathInfo.st_ino == pinned.st_ino else {
            throw OrchestrationError("Could not pin this engineer's Space for writing.")
        }
        let base = PiHome.canonical(home.directory.path)
        let folder = lead ? home.sessionDirectory(forCwd: cwd) : home.orchestratorSession(session)
        let sessionPath = lead ? base + "/sessions/" + folder.lastPathComponent : base + "/orchestrator-sessions/" + session
        guard !session.isEmpty, !session.contains("/"), session != ".", session != "..",
              PiHome.canonical(folder.path) == sessionPath,
              !PiHome.isInside(base, space), !PiHome.isInside(space, base) else {
            throw OrchestrationError("This assignment would expose Shepherd's private files for writing.")
        }
        // Refuse before even creating a temporary directory inside a read-only Space.
        // Resolve again below in case the parent changed during preparation.
        let unsafeTemp = OrchestrationError("Cannot keep this read-only engineer's temporary files outside its Space.")
        if readOnly, PiHome.isInside(PiHome.canonical(temporaryDirectory.path), space) { throw unsafeTemp }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // A follow-up reopens a persistent session; a hard link there would grant
        // the worker a second writable name for an otherwise protected file.
        try Self.checkLinks(in: folder.path)
        let tmp = temporaryDirectory.appendingPathComponent("shepherd-turn-" + UUID().uuidString)
        guard mkdir(tmp.path, 0o700) == 0 else { throw OrchestrationError("Cannot prepare private temporary storage.") }
        temporary = tmp
        let tempPath = PiHome.canonical(tmp.path)
        if readOnly, PiHome.isInside(space, tempPath) || PiHome.isInside(tempPath, space) {
            try? FileManager.default.removeItem(at: tmp)
            throw unsafeTemp
        }
        // Parameters are data, never interpolated into the sandbox language. pi's read locks
        // are directories beside the JSON files. The files themselves stay read-only.
        for name in ["settings.json.lock"] {
            var lock = stat()
            let result = lstat(base + "/" + name, &lock)
            guard (result == -1 && errno == ENOENT) || (result == 0 && lock.st_mode & S_IFMT == S_IFDIR) else {
                try? FileManager.default.removeItem(at: tmp)
                throw OrchestrationError("Unsafe pi lock path. Cannot start this engineer.")
            }
        }
        arguments = ["/usr/bin/sandbox-exec", "-D", "SPACE=" + space,
                     "-D", "SESSION=" + sessionPath,
                     "-D", "TEMP=" + tempPath,
                     "-D", "AUTH=" + base + "/auth.json", "-D", "BACKUP=" + base + "/auth.json.bak",
                     "-D", "ACCOUNTS=" + base + "/shepherd-accounts.json",
                     "-D", "MODELS=" + base + "/models.json", "-D", "MCP=" + base + "/mcp.json",
                     "-D", "MODEL_SNAPSHOTS=" + base + "/.shepherd-models",
                     "-D", "MCP_AUTH=" + base + "/mcp-auth.json",
                     "-D", "SETTINGS_LOCK=" + base + "/settings.json.lock", "-p", Self.profile(readOnly: readOnly)]
    }

    func wrap(_ command: SessionCommand) -> SessionCommand {
        var result = command
        result.argv = arguments + command.argv
        for key in ["TMPDIR", "TMP", "TEMP"] { result.env[key] = temporary.path }
        return result
    }
}

extension PiHome {
    func orchestratorSession(_ id: String) -> URL {
        directory.appendingPathComponent("orchestrator-sessions").appendingPathComponent(id)
    }
}
