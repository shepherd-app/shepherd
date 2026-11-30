import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// What the host's start-up must not make the app wait for. The host answers the app's hello on its server queue, so whatever holds
/// that queue holds the hello: the fleet's start used to register a file events stream on it, an answer from the system's file
/// events service that took seconds on a Mac busy writing files (many agents at work), and the app waited the same seconds
/// (`HostStartTimingTests` measures a real host: a median hello of 1 s and a worst of 3.8 s under load became 0.2 s).
@Suite("Host start responsiveness", .serialized, .integrationTimeLimit)
struct HostStartResponsivenessTests {
    /// The hello and state a host answers while the fleet's file events registration is held for as long as the test holds it.
    @Test func aSlowFileEventsRegistrationDoesNotHoldTheAppsHello() async throws {
        let dir = try makeScratchDirectory("hello")
        // A Mac this host is paired with, which is what starts the fleet's sync (and its watches) at all.
        let fleet = dir.appendingPathComponent("fleet", isDirectory: true)
        try FileManager.default.createDirectory(at: fleet, withIntermediateDirectories: true)
        let peer = ["hostID": UUID().uuidString, "name": "Mac mini", "kind": "mac", "pairedAt": 1_700_000_000_000.0] as [String: Any]
        try JSONSerialization.data(withJSONObject: ["peers": [peer]]).write(to: fleet.appendingPathComponent("peers.json"))
        let pi = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)

        let held = Locked(false)
        let release = DispatchSemaphore(value: 0)
        // The registration is held until the app has its hello, or until this long has passed: a host that waits for it has not answered
        // by then, however loaded the machine is (a bound on the hello's own time would fail on a busy one).
        let safety = DispatchTime.now() + .seconds(30)
        let previous = FleetWatcher.beforeRegisteringStream
        FleetWatcher.beforeRegisteringStream = { folders in
            guard folders.contains(where: { $0.hasPrefix(dir.path) || $0.hasPrefix(PiHome.canonical(dir.path)) }) else { previous?(folders); return }
            held.withValue { $0 = true }
            _ = release.wait(timeout: safety)
        }
        defer { FleetWatcher.beforeRegisteringStream = previous; release.signal() }

        let h = try ScratchServer(dir: dir, pi: pi)
        defer { h.stop() }
        h.server.configureFleet(name: "Held", advertises: false)
        let socket = dir.appendingPathComponent("h.sock").path
        try await h.server.listenLocal(path: socket)
        h.server.startFleet()
        try await eventually("the fleet to reach its file events registration", timeout: .seconds(10)) { held.current }

        let client = RemoteHostClient(localSocket: socket)
        defer { client.disconnect() }
        let began = ContinuousClock.now
        _ = try await client.connect(host: "", port: 0, token: "", clientName: "start-responsiveness", fetchesState: true)
        let waited = began.duration(to: .now)
        let stillHeld = DispatchTime.now() < safety
        release.signal()
        #expect(stillHeld, "the hello and the state came \(waited) after the app asked, only once the registration was let go: the host's queue waits for it")
    }
}
