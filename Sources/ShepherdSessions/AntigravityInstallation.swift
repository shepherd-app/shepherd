import Darwin
import Foundation
import Security
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Shepherd's own copy of Google's Antigravity CLI (`agy`): what it must be before a thread runs on it.
enum AntigravityInstallation {
    /// The first version whose `agy acp` Shepherd runs.
    static let minimumVersion = "1.6.1"
    /// The program's name in an installed version's folder (`HarnessRuntimeStore`).
    static let program = "agy"

    enum Status: Equatable, Sendable {
        case missing, unsigned, unreadable
        case tooOld(version: String)
        case ready(version: String, binary: URL)

        /// Why no thread can start on it; nil for a ready one.
        var reason: String? {
            switch self {
            case .missing: AntigravityPresentation.notInstalled
            case .unsigned: "Antigravity isn’t signed by Google, so Shepherd won’t run it. Reinstall it."
            case .unreadable: "Couldn’t read Antigravity’s version. Check again, or reinstall it."
            case .tooOld(let version):
                "Antigravity \(version) is too old. Update it to \(AntigravityInstallation.minimumVersion) or later."
            case .ready: nil
            }
        }
    }

    /// The version in what `agy --version` printed, as written; nil when its first line names none.
    static func version(in output: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).first,
              let match = line.firstMatch(of: #/(?:^|[^0-9.])([0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8})/#) else { return nil }
        return String(match.1)
    }

    /// Compared as numbers: 1.10.0 is later than 1.6.1.
    static func isSupported(_ version: String) -> Bool {
        func numbers(_ value: String) -> [Int] { value.split(separator: ".").map { Int($0) ?? 0 } }
        return !numbers(version).lexicographicallyPrecedes(numbers(minimumVersion))
    }

    struct Unsigned: Error {}

    /// Google's Developer ID signature, whole and unaltered.
    static func verify(_ binary: URL) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        let expression = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw Unsigned() }
    }
}

/// What this process last found of the installed `agy`, kept by the file's path and modification date so an unchanged one
/// is neither verified nor run again. `refresh` blocks, so it never runs on main or the server queue; `snapshot` never does.
public final class AntigravityDiscovery: @unchecked Sendable {
    private static let own = HarnessRuntimeStore(root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses", isDirectory: true))
    public static let shared = AntigravityDiscovery(runtimes: own)

    /// The one for `runtimes`: everything in this process that reads its own shares one, so a program is verified once.
    static func of(_ runtimes: HarnessRuntimeStore) -> AntigravityDiscovery {
        runtimes.root.standardizedFileURL.path == own.root.standardizedFileURL.path ? shared : AntigravityDiscovery(runtimes: runtimes)
    }

    private struct Key: Equatable {
        var path: String
        var seconds: Int
        var nanoseconds: Int
    }

    /// Nil only where a test says what was found.
    let runtimes: HarnessRuntimeStore?
    private let lock = NSLock()
    /// One look at a time, so an older answer never replaces a newer one.
    private let looking = NSLock()
    private var found: AntigravityInstallation.Status?
    private var key: Key?
    private var searched: String?
    private var connections: [String: String]?
    private let loginPathReader: @Sendable () -> String?
    private let verify: @Sendable (URL) throws -> Void
    private let timeout: TimeInterval

    init(runtimes: HarnessRuntimeStore? = nil,
         loginPath: @escaping @Sendable () -> String? = { LoginShell.path },
         verify: @escaping @Sendable (URL) throws -> Void = { try AntigravityInstallation.verify($0) },
         timeout: TimeInterval = 10,
         found: AntigravityInstallation.Status? = nil,
         connections: [String: String]? = nil) {
        self.runtimes = runtimes
        self.found = found
        self.connections = connections
        loginPathReader = loginPath
        self.verify = verify
        self.timeout = timeout
    }

    private var active: URL? {
        runtimes?.active(AgentEngine.antigravity.rawValue)?.appendingPathComponent(AntigravityInstallation.program, isDirectory: false)
    }

    /// Nil until the first look at an installed one finishes. Through an update it stays the version looked at last, whose
    /// files are kept, until the new one has been looked at.
    var snapshot: AntigravityInstallation.Status? {
        let last = lock.withLock { found }
        guard runtimes != nil else { return last }
        guard active != nil else { return .missing }
        switch last {
        case .missing?: return nil
        case .ready(_, let binary)? where access(binary.path, X_OK) != 0: return nil
        default: return last
        }
    }

    /// Signs in from a terminal: agy opens the browser itself. The variable stops agy from updating the managed copy.
    public var signInCommand: String? {
        guard case .ready(_, let binary)? = snapshot else { return nil }
        return "\(AntigravityHarness.noUpdates.name)=\(AntigravityHarness.noUpdates.value) \(CaptureSummary.shellQuoted(binary.path)) login"
    }

    /// The login shell's PATH as the last look read it.
    var loginPath: String? { lock.withLock { searched } }

    /// `host`'s environment, with the login shell's proxies and SSH agent as the last look read them.
    func inherited(_ host: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        HarnessConnections.apply(lock.withLock { connections }, to: host)
    }

    /// Installed, looked at, and nothing a thread can run on.
    public var isBroken: Bool {
        switch snapshot {
        case nil, .missing?, .ready?: false
        case .unsigned?, .unreadable?, .tooOld?: true
        }
    }

    /// Why no thread can start on agy now; nil when one can.
    public var unavailableReason: String? {
        guard let snapshot else { return "Shepherd is still checking Antigravity on this Mac. Try again." }
        return snapshot.reason
    }

    /// Looks again, and says whether what it found changed. Blocking.
    public func look(force: Bool = false) -> Bool {
        let before = snapshot
        return refresh(force: force) != before
    }

    /// Looks again. `force` verifies and asks an unchanged file again.
    @discardableResult
    func refresh(force: Bool = false) -> AntigravityInstallation.Status {
        looking.lock()
        defer { looking.unlock() }
        guard runtimes != nil else { return snapshot ?? .missing }
        let loginPath = loginPathReader(), shell = HarnessConnections.read()
        lock.withLock { connections = shell }
        guard let binary = active else { return keep(.missing, key: nil, loginPath: loginPath) }
        var info = stat()
        guard stat(binary.path, &info) == 0 else { return keep(.missing, key: nil, loginPath: loginPath) }
        let now = Key(path: binary.path, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        if !force, let kept = lock.withLock({ key == now ? found : nil }) { return keep(kept, key: now, loginPath: loginPath) }
        do { try verify(binary) } catch { return keep(.unsigned, key: now, loginPath: loginPath) }
        // A version that couldn't be read may be read next time.
        guard let version = printedVersion(of: binary, loginPath: loginPath) else { return keep(.unreadable, key: nil, loginPath: loginPath) }
        let status: AntigravityInstallation.Status = AntigravityInstallation.isSupported(version)
            ? .ready(version: version, binary: binary) : .tooOld(version: version)
        return keep(status, key: now, loginPath: loginPath)
    }

    private func keep(_ status: AntigravityInstallation.Status, key: Key?, loginPath: String?) -> AntigravityInstallation.Status {
        lock.withLock {
            found = status
            self.key = key
            searched = loginPath
        }
        return status
    }

    private func printedVersion(of binary: URL, loginPath: String?) -> String? {
        let environment = AntigravityHarness.environment(inherited: ProcessInfo.processInfo.environment, loginPath: loginPath)
        guard let result = try? BoundedCommand.run([binary.path, "--version"], environment: environment, input: Data(),
                                                   timeout: timeout, outputLimit: 4 << 10),
              result.status == 0 else { return nil }
        return AntigravityInstallation.version(in: String(decoding: result.output, as: UTF8.self))
    }
}
