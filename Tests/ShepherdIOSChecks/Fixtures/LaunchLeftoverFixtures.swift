import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The composer's + on a thread whose host takes no images, and on one whose agent is still starting (UI flows: LaunchLeftoverFlows).
extension FixtureCatalog {
    static var launchLeftovers: [FixtureScreen] {
        [
            // build-01's thread: no images, no commands: its composer has no + at all.
            FixtureScreen(name: "thread-no-images", routes: [.thread(FixtureData.ref(FixtureData.buffer, on: FixtureData.buildBox))]),
            // Studio's thread, its agent still starting: the first seconds answer with the saved session (read-only, no actions), then pi's own.
            FixtureScreen(name: "thread-starting", hosts: LaunchLeftoverFixture.startingHosts(), routes: [.thread(FixtureData.ref(FixtureData.preview))]),
        ]
    }
}

enum LaunchLeftoverFixture {
    /// How long the agent takes to start, from the first snapshot asked.
    static let startupSeconds = 4.0

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Date?
        func elapsed() -> TimeInterval {
            lock.withLock {
                let start = first ?? Date()
                first = start
                return Date().timeIntervalSince(start)
            }
        }
    }

    static func startingHosts() -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        let clock = Clock()
        let ready = ThreadFixtures.rpc(FixtureData.thread())
        var saved = FixtureData.thread()
        saved.supportedActions = []
        saved.preview = true
        let previous = hosts[0].reply
        hosts[0].reply = { request in
            guard case .nativeThread(let id, let agentID, .snapshot) = request, agentID == FixtureData.preview else { return previous?(request) }
            return .nativeThread(id: id, result: .snapshot(value: clock.elapsed() < startupSeconds ? saved : ready))
        }
        return hosts
    }
}
