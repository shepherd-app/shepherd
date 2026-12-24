import Darwin
import Dispatch
import Foundation
import ShepherdCore
import ShepherdRemote

/// The background host's handoff to another build: once its bundle on disk changes (an update, a
/// downgrade, or the app moved to the Trash) or a newer app asks (`drain`), the host keeps
/// serving, and each working agent holds before its next model request once its tool calls are
/// done (`parkForUpdate`), without a word to the model. The host exits once every agent is idle or
/// parked and none is blocked or starting, or at the cap. launchd's KeepAlive then starts the
/// bundle that is there now; parked and interrupted interactive turns resume there through
/// `AgentRecoveryStore`.
///
/// Holding is only worth it when the host can then exit: while an agent that won't park is busy (a
/// question, a Project coordinator or worker, an unattended agent: `SessionServer.drainHeldOpen`),
/// nothing parks and those already parked go on, so new work runs on this build until it settles.
@MainActor
public final class HostDrain {
    /// How long a drain waits for agents before the host exits anyway (plan #460, C5). No turn waits
    /// on it (parks give way while an agent that won't park works), so it only bounds how long an
    /// update waits for unattended and Project work, which the exit ends without resuming.
    public nonisolated static let cap: Duration = .seconds(2 * 60 * 60)

    public private(set) var draining = false
    private let server: SessionServer
    private let cap: Duration
    private let poll: Duration
    /// Becomes the new build with everything still running (`HostHandoff`); returns only when it didn't: why not at this instant,
    /// or nil when the build there now can't take over.
    private let handOver: (@MainActor () async -> String?)?
    private let exit: @MainActor () -> Void
    private var task: Task<Void, Never>?

    /// `exit` ends the host (stop the server, exit the process); tests pass their own.
    public init(server: SessionServer, cap: Duration = HostDrain.cap, poll: Duration = .seconds(5),
                handOver: (@MainActor () async -> String?)? = nil, exit: @escaping @MainActor () -> Void) {
        self.server = server
        self.cap = cap
        self.poll = poll
        self.handOver = handOver
        self.exit = exit
    }

    /// Starts draining; a second call changes nothing.
    public func begin(_ reason: String) {
        guard !draining else { return }
        draining = true
        ShepherdLog.info("host draining (build \(server.hostBuild ?? "?")): \(reason)")
        guard let handOver else { return waitAndExit() }
        task = Task { [weak self] in
            var said: String?
            let started = ContinuousClock.now
            while !Task.isCancelled {
                // Everything it waits for ends by itself; should something not, the update still happens.
                let limit = self?.cap ?? .zero
                guard started.duration(to: .now) < limit else {
                    ShepherdLog.warning("no instant to become the new build in \(limit); waiting for the agents instead")
                    self?.waitAndExit()
                    return
                }
                guard let reason = await handOver() else {
                    ShepherdLog.warning("the new build can't take over a running host; waiting for the agents instead")
                    self?.waitAndExit()
                    return
                }
                if reason != said {
                    ShepherdLog.info("host waiting to become the new build: \(reason)")
                    said = reason
                }
                // What it waits for passes in moments, so it looks often at first.
                try? await Task.sleep(for: started.duration(to: .now) < .seconds(30) ? .milliseconds(100) : .seconds(1))
            }
        }
    }

    /// The way out for a build that can't take over: agents hold or finish, then the host exits and launchd starts the new one.
    private func waitAndExit() {
        // From now on each agent holds at its next clean boundary (`parkForUpdate`) rather than the host waiting for every
        // one to finish: the next build resumes the parked turns.
        server.queue.async { [server] in server.beginParkingForUpdate() }
        let deadline = ContinuousClock.now.advanced(by: cap)
        // ponytail: polls every few seconds; a state observer if exits need to be prompter.
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                var quiet = self.server.quietForDrain
                // The server queue is asked only when a restored goal may be what holds: a drain must end while that queue is busy.
                if !quiet, self.server.state.agents.contains(where: { $0.goalWaitingOn != nil }) {
                    let dormant = await self.server.enqueueValue { [server = self.server] in server.dormantGoalAgents }
                    quiet = self.server.quietForDrain(ignoring: dormant)
                }
                if quiet {
                    ShepherdLog.info("host drained")
                    return self.exit()
                }
                if ContinuousClock.now >= deadline {
                    ShepherdLog.warning("host drain reached its cap; exiting with agents still busy")
                    return self.exit()
                }
                self.server.queue.async { [server = self.server] in server.releaseParksWhileDrainHeldOpen() }
                try? await Task.sleep(for: self.poll)
            }
        }
    }
}

extension SessionServer {
    /// No agent working (unless parked at a boundary for the update), blocked or starting: what a draining host waits for.
    @MainActor var quietForDrain: Bool { quietForDrain(ignoring: []) }

    /// `dormant`: agents a restored goal keeps blocked with nothing running (`dormantGoalAgents`).
    @MainActor func quietForDrain(ignoring dormant: Set<AgentID>) -> Bool {
        spawningAgents == 0 && startingAutomationRuns.isEmpty
            && !state.agents.contains {
                $0.status == .working && !parkedAgents.contains($0.id) || $0.status == .blocked && !dormant.contains($0.id)
            }
    }
}

/// Watches a bundle's `CFBundleVersion` on disk: on a file-system event on the bundle folder and
/// every `every`, read fresh (never through `Bundle`, which caches). `changed` runs once, on main,
/// with the version now there (nil when the bundle is gone or unreadable).
public final class BundleVersionWatch: @unchecked Sendable {
    private let bundle: URL
    private let running: String?
    private let changed: @MainActor (String?) -> Void
    private let queue = DispatchQueue(label: "shepherd.bundle-watch")
    private var source: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    private var fired = false

    public init(bundle: URL, running: String?, every: DispatchTimeInterval = .seconds(5 * 60),
                changed: @escaping @MainActor (String?) -> Void) {
        self.bundle = bundle
        self.running = running
        self.changed = changed
        queue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + every, repeating: every)
            timer.setEventHandler { [weak self] in self?.check() }
            timer.activate()
            self.timer = timer
            // Watch, then read: a change before the source opened is caught by the read.
            self.watch()
            self.check()
        }
    }

    public static func version(of bundle: URL) -> String? {
        NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String
    }

    public func cancel() {
        queue.async {
            self.source?.cancel()
            self.timer?.cancel()
        }
    }

    /// (Re)opens the event source on whatever is at the bundle's path now: a replaced bundle is a
    /// new folder, and the old descriptor follows the old one.
    private func watch() {
        source?.cancel()
        source = nil
        let fd = open(bundle.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .attrib, .link, .revoke], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.check()
            if !self.fired { self.watch() }
        }
        source.setCancelHandler { close(fd) }
        source.activate()
        self.source = source
    }

    private func check() {
        guard !fired else { return }
        let now = Self.version(of: bundle)
        guard now != running else { return }
        fired = true
        source?.cancel()
        timer?.cancel()
        let changed = changed
        DispatchQueue.main.async { MainActor.assumeIsolated { changed(now) } }
    }
}
