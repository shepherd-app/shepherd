import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// What every thread's start does besides starting pi, counted: a thread start used to read the system's trusted roots again
/// (one call to the trust service per certificate) and a host's first one also ran a login shell.
@Suite("Thread start cost", .integrationTimeLimit)
struct ThreadStartCostTests {
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// Reads of `home`'s roots, whatever else installs a home in this process meanwhile.
    private func counting(_ home: PiHome, _ reads: Reads) -> (URL) -> [(der: Data, denied: Bool)] {
        let own = home.keychainCertificatesFile
        let before = PiHome.readKeychainCertificates
        return { file in
            if file == own { reads.add(); return [] }
            return before(file)
        }
    }

    @Test func aHostReadsTheTrustedRootsOnceHoweverManyThreadsStart() throws {
        let dir = try makeScratchDirectory("start-cost")
        let home = PiHome(directory: dir.appendingPathComponent("pi", isDirectory: true),
                          engine: PiEngine(command: ["/bin/true"], packageDirectory: "/engine/package", version: "1.0.0", node: .onPath("node")))
        let reads = Reads()
        let original = PiHome.readKeychainCertificates
        PiHome.readKeychainCertificates = counting(home, reads)
        defer { PiHome.readKeychainCertificates = original }
        for _ in 0..<20 { _ = try home.install() }
        #expect(reads.value == 1, "twenty thread starts: the trust service was asked once (it was twenty times)")
    }

    @Test func warmingUpDoesTheFirstThreadsReadSoTheFirstThreadDoesNone() async throws {
        let dir = try makeScratchDirectory("start-warm")
        let setup = PiSetup(engine: PiEngine(command: ["/bin/true"], packageDirectory: "/engine/package", version: "1.0.0", node: .onPath("node")),
                            home: dir.appendingPathComponent("pi", isDirectory: true), yourPi: YourPiLocator(.fixed(nil)))
        let reads = Reads()
        let original = PiHome.readKeychainCertificates
        PiHome.readKeychainCertificates = counting(setup.files, reads)
        defer { PiHome.readKeychainCertificates = original }
        setup.warmUp()
        #expect(reads.value == 1)
        _ = try setup.files.install()
        #expect(reads.value == 1, "the first thread's start finds the roots already read")
    }

    /// pi's settings are checked at every thread's start. Taking the lock for a check that finds nothing to change made and removed
    /// a folder in pi's home each time, and the fleet's watcher of that home answered each with a scan of what it syncs.
    @Test func aStartThatChangesNothingInPiSettingsNeverTakesItsLock() throws {
        let dir = try makeScratchDirectory("start-lock")
        let home = PiHome(directory: dir.appendingPathComponent("pi", isDirectory: true),
                          engine: PiEngine(command: ["/bin/true"], packageDirectory: "/engine/package", version: "1.0.0", node: .onPath("node")))
        _ = try home.install()
        try home.configureCodemode(false)
        // Someone else holds pi's settings lock: a start that has to write would wait for it and fail, one that doesn't need not.
        let lock = home.settings.deletingLastPathComponent().appendingPathComponent("settings.json.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: lock) }
        let started = ContinuousClock.now
        _ = try home.install()
        try home.configureCodemode(false)
        #expect(started.duration(to: .now) < .seconds(4), "it didn't wait out the lock (its patience is five seconds)")
        #expect(FileManager.default.fileExists(atPath: lock.path), "and left the other holder's lock alone")
    }
}
