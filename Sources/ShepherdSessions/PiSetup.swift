import Foundation
import ShepherdProtocol
import ShepherdRemote

/// Which pi Shepherd runs and the home it runs it in, resolved once where the app starts and
/// passed in from there: the server holds it, and everything that launches pi, reads its config
/// or touches its sessions takes it (or a part of it) from the server. Code under test never
/// reads these from the process environment itself.
///
/// The home is always `<support directory>/pi`, never the app's own `PI_CODING_AGENT_DIR` (which
/// a Shepherd started from an agent's shell inherits). Shepherd is isolated from standalone pi:
/// it never reads the user's own pi home or a project's `.pi/`, and nothing is copied from them.
public struct PiSetup: Sendable {
    /// What the launcher starts.
    public var engine: PiEngine { files.engine }
    /// Shepherd's pi home, and the files it writes there.
    public let files: PiHome
    /// The model catalog, asked of Shepherd's pi, kept for this setup's lifetime.
    public let catalog: PiModelCatalog
    /// The user's home folder, which no agent's pi trusts as a project.
    public let userHome: String

    public init(engine: PiEngine, home: URL, userHome: String = PiHome.environmentHome) {
        let files = PiHome(directory: home, engine: engine, userHome: userHome)
        self.files = files
        self.userHome = userHome
        catalog = PiModelCatalog(home: files, ready: { PiSetup.prepare(files) == nil })
    }

    /// Shepherd's pi home: `PI_CODING_AGENT_DIR` for every pi it starts.
    public var home: URL { files.directory }
    /// The launcher every launch goes through.
    public var launcher: URL { files.launcher }
    /// Where pi keeps its session files: `<home>/sessions`.
    public var sessionsRoot: URL { files.sessions }

    /// The folder an agent's sessions in `cwd` live in, which every launch names with
    /// `--session-dir`: `<home>/sessions/--<cwd>--`, pi's own name for it.
    public func sessionDirectory(forCwd cwd: String) -> URL {
        files.sessionDirectory(forCwd: cwd)
    }

    /// The setup for an environment: the engine `PiEngine.locate` finds in `app` and the home in
    /// the environment's support directory.
    public static func resolve(environment: [String: String], app: URL = Bundle.main.bundleURL,
                               edition: ShepherdEdition = .current) -> PiSetup {
        let support = ShepherdPaths.supportDirectory(environment: environment, edition: edition)
        #if SHEPHERD_MANAGED_ENGINES
        if environment[PiEngine.overrideEnvKey] == nil {
            return PiSetup(engine: .managed(root: support.appendingPathComponent("harnesses")),
                           home: support.appendingPathComponent("pi", isDirectory: true))
        }
        #endif
        return PiSetup(engine: PiEngine.locate(environment: environment, app: app),
                       home: support.appendingPathComponent("pi", isDirectory: true))
    }

    /// The app's: resolved from the process environment the first time it is asked for. In a
    /// test process that environment is the scratch one `ShepherdTestIsolation` set as it loaded.
    public static let app = resolve(environment: ProcessInfo.processInfo.environment)

    // MARK: Shepherd's own pi-home state

    /// Shepherd's own state in its pi home: what was brought over long ago (now Shepherd's own
    /// files) and the extensions switched on or added since. Never reads standalone pi.
    public func importedState() -> YourPiImport {
        YourPiImport(home: files, userHome: userHome)
    }

    // MARK: Before a launch

    /// Why no pi may start in this home; nil when it may. Writes Shepherd's files into the home.
    /// Blocking (pi's settings lock): call it off the main thread and the server queue.
    public func prepare() -> PiHomeProblem? {
        Self.prepare(files)
    }

    /// What a host's first thread would otherwise wait for, on top of pi itself: reading the
    /// system's trusted roots. Kept for the life of the process (refreshed every five minutes),
    /// so a host that has done it at start gives its first thread what its hundredth gets. Blocking.
    public func warmUp() {
        files.refreshKeychainCertificates()
    }

    static func prepare(_ files: PiHome) -> PiHomeProblem? {
        do {
            for note in try files.install() { ShepherdLog.info(note) }
        } catch {
            return PiHomeProblem("Shepherd couldn't set up its pi home at \(files.directory.path): \(error)")
        }
        // Shepherd's switched-on extensions, each checked: one whose files are gone, or that
        // failed to load and hasn't changed since, stays out of this launch.
        do {
            try YourPiImport(home: files, userHome: files.userHome).applyExtensions()
        } catch {
            ShepherdLog.info("Shepherd couldn't check its extensions in its pi: \(error)")
        }
        return nil
    }

}

/// Why Shepherd won't start pi in its home.
public struct PiHomeProblem: Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}
