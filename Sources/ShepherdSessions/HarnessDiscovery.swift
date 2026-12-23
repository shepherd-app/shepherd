import Darwin
import Foundation
import Security
import ShepherdCore
import ShepherdProtocol

/// A maker's program that Shepherd installs (`HarnessInstaller`) and checks before a thread runs on it.
public protocol HarnessProgram {
    static var engine: AgentEngine { get }
    /// Where the program is in an installed version's folder (`HarnessRuntimeStore`).
    static var program: String { get }
    /// The oldest version Shepherd runs.
    static var minimumVersion: String { get }
    /// The certificate team of its maker's Developer ID.
    static var team: String { get }
    /// The one for Shepherd's own support folder.
    static var discovery: HarnessDiscovery<Self> { get }
    /// Said while the first look hasn't finished.
    static var stillChecking: String { get }

    /// Why no thread can start on it; nil for a ready one.
    static func reason(_ status: HarnessProgramStatus<Self>) -> String?
    /// The version in what `--version` printed; nil when it names none.
    static func version(in output: String) -> String?
    /// What `--version` is run with, beside `support`.
    static func environment(support: URL, loginPath: String?) throws -> [String: String]
}

extension HarnessProgram {
    /// Compared as numbers: 1.10.0 is later than 1.6.1.
    static func isSupported(_ version: String) -> Bool {
        func numbers(_ value: String) -> [Int] { value.split(separator: ".").map { Int($0) ?? 0 } }
        return !numbers(version).lexicographicallyPrecedes(numbers(minimumVersion))
    }

    /// Its maker's Developer ID signature, whole and unaltered.
    static func verify(_ binary: URL) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        let expression = #"anchor apple generic and certificate leaf[subject.OU] = "\#(team)" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw HarnessUnsigned() }
    }
}

struct HarnessUnsigned: Error {}

public enum HarnessProgramStatus<Program: HarnessProgram>: Equatable, Sendable {
    case missing, unsigned, unreadable
    case tooOld(version: String)
    case ready(version: String, binary: URL)

    var reason: String? { Program.reason(self) }
}

/// What this process last found of an installed program, kept by the file's path and modification date so an unchanged one
/// is neither verified nor run again. `refresh` blocks, so it never runs on main or the server queue; `snapshot` never does.
public final class HarnessDiscovery<Program: HarnessProgram>: @unchecked Sendable {
    typealias Status = HarnessProgramStatus<Program>

    public static var shared: HarnessDiscovery { Program.discovery }

    /// The one for `runtimes`: everything in this process that reads its own shares one, so a program is verified once.
    static func of(_ runtimes: HarnessRuntimeStore) -> HarnessDiscovery {
        let own = shared
        return runtimes.root.standardizedFileURL.path == own.runtimes?.root.standardizedFileURL.path ? own : HarnessDiscovery(runtimes: runtimes)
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
    private var found: Status?
    private var key: Key?
    private var searched: String?
    private var connections: [String: String]?
    private var watchers: [ObjectIdentifier: @Sendable () -> Void] = [:]
    private let loginPathReader: @Sendable () -> String?
    private let verify: @Sendable (URL) throws -> Void
    private let timeout: TimeInterval

    init(runtimes: HarnessRuntimeStore? = nil,
         loginPath: @escaping @Sendable () -> String? = { LoginShell.path },
         verify: @escaping @Sendable (URL) throws -> Void = { try Program.verify($0) },
         timeout: TimeInterval = 10,
         found: HarnessProgramStatus<Program>? = nil,
         connections: [String: String]? = nil) {
        self.runtimes = runtimes
        self.found = found
        self.connections = connections
        loginPathReader = loginPath
        self.verify = verify
        self.timeout = timeout
    }

    private var active: URL? {
        runtimes?.active(Program.engine.rawValue)?.appendingPathComponent(Program.program, isDirectory: false)
    }

    /// Nil until the first look at an installed one finishes. Through an update it stays the version looked at last, whose
    /// files are kept, until the new one has been looked at.
    var snapshot: Status? {
        let last = lock.withLock { found }
        guard runtimes != nil else { return last }
        guard active != nil else { return .missing }
        switch last {
        case .missing?: return nil
        case .ready(_, let binary)? where access(binary.path, X_OK) != 0: return nil
        default: return last
        }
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

    /// Why no thread can start on it now; nil when one can.
    public var unavailableReason: String? {
        guard let snapshot else { return Program.stillChecking }
        return snapshot.reason
    }

    /// `changed` runs when a look finds something new, whoever looked, on the thread that did. `owner` is not kept, and
    /// stops watching before it goes.
    func watch(_ owner: AnyObject, _ changed: @escaping @Sendable () -> Void) {
        lock.withLock { watchers[ObjectIdentifier(owner)] = changed }
    }

    func unwatch(_ owner: AnyObject) {
        lock.withLock { watchers[ObjectIdentifier(owner)] = nil }
    }

    /// Looks again, and says whether what it found changed. Blocking.
    public func look(force: Bool = false) -> Bool {
        let before = snapshot
        return refresh(force: force) != before
    }

    /// Looks again. `force` verifies and asks an unchanged file again.
    @discardableResult
    func refresh(force: Bool = false) -> HarnessProgramStatus<Program> {
        let (status, told) = search(force: force)
        for tell in told { tell() }
        return status
    }

    /// What was found, and who is to be told of it: nobody when it is what the last look found.
    private func search(force: Bool) -> (Status, [@Sendable () -> Void]) {
        looking.lock()
        defer { looking.unlock() }
        guard let runtimes else { return (snapshot ?? .missing, []) }
        let loginPath = loginPathReader(), shell = HarnessConnections.read()
        lock.withLock { connections = shell }
        let (status, seen) = look(in: runtimes, loginPath: loginPath, force: force)
        return lock.withLock {
            let changed = found != status
            found = status
            key = seen
            searched = loginPath
            return (status, changed ? Array(watchers.values) : [])
        }
    }

    private func look(in runtimes: HarnessRuntimeStore, loginPath: String?, force: Bool) -> (Status, Key?) {
        var info = stat()
        guard let binary = active, stat(binary.path, &info) == 0 else { return (.missing, nil) }
        let now = Key(path: binary.path, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        if !force, let kept = lock.withLock({ key == now ? found : nil }) { return (kept, now) }
        do { try verify(binary) } catch { return (.unsigned, now) }
        // A version that couldn't be read may be read next time.
        guard let version = printedVersion(of: binary, support: runtimes.root.deletingLastPathComponent(), loginPath: loginPath) else {
            return (.unreadable, nil)
        }
        return (Program.isSupported(version) ? .ready(version: version, binary: binary) : .tooOld(version: version), now)
    }

    private func printedVersion(of binary: URL, support: URL, loginPath: String?) -> String? {
        guard let environment = try? Program.environment(support: support, loginPath: loginPath),
              let result = try? BoundedCommand.run([binary.path, "--version"], environment: environment, input: Data(),
                                                   timeout: timeout, outputLimit: 4 << 10),
              result.status == 0 else { return nil }
        return Program.version(in: String(decoding: result.output, as: UTF8.self))
    }
}

extension HarnessRuntimeStore {
    /// Where every edition of the app keeps what it installs.
    static let own = HarnessRuntimeStore(root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses", isDirectory: true))
}
