import Foundation

/// A helper command a test relies on (mkdtemp, git, a setup script) failed.
public struct CommandFailure: Error, CustomStringConvertible {
    public let command: String
    public let detail: String

    public init(_ command: String, _ detail: String) {
        self.command = command
        self.detail = detail
    }

    public var description: String { "\(command) failed: \(detail)" }
}

/// Which disk a scratch directory is on.
public enum ScratchDisk: Sendable {
    /// Where `TMPDIR` is: any disk, a second one on the CI Mac.
    case process
    /// The system disk, whatever `TMPDIR` is: only there does a folder have more than one spelling ("/var/…", "/private/var/…" and
    /// "/System/Volumes/Data/private/var/…"). For tests about those spellings; it is handed out by the first.
    case system
}

/// A new, uniquely named scratch directory inside the process's isolation root, removed by the
/// caller (and with the root when the process exits). `mkdtemp` guarantees no two parallel tests
/// share one, and the root is short enough for socket paths (`sun_path` caps them at 104 bytes).
public func makeScratchDirectory(_ label: String = "shepherd", on disk: ScratchDisk = .process) throws -> URL {
    guard let root = disk == .system ? TestProcess.systemRoot : TestProcess.root else {
        throw CommandFailure("scratch root on the system disk", "the per-user temporary directory can't be written")
    }
    var template = Array(root.appendingPathComponent("\(label)-XXXXXX").path.utf8CString)
    let created = template.withUnsafeMutableBufferPointer { buffer -> String? in
        guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
        return String(cString: base)
    }
    guard let created else {
        throw CommandFailure("mkdtemp \(label)-XXXXXX", String(cString: strerror(errno)))
    }
    return URL(fileURLWithPath: created, isDirectory: true)
}

/// Scratch directories a suite hands out one by one, removed when the suite's instance goes. Swift
/// Testing makes a new instance of a suite for every test, so a `let scratch = ScratchDirectories()`
/// property gives each test its own directories and removes them when the test ends, without a
/// `defer` in every test that uses a helper to make one.
public final class ScratchDirectories: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [URL] = []

    public init() {}

    public func make(_ label: String = "shepherd", on disk: ScratchDisk = .process) throws -> URL {
        let directory = try makeScratchDirectory(label, on: disk)
        lock.withLock { made.append(directory) }
        return directory
    }

    deinit { for directory in made { try? FileManager.default.removeItem(at: directory) } }
}
