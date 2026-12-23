import Darwin
import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// The apps Shepherd runs in the background (`AppProcesses`): real processes in their own groups.
/// Output is captured, Stop ends the whole group (a child the command spawned too), an exit is
/// seen with its code, two spaces' apps of one name stay apart, and quitting stops every app.
@Suite("App processes", .integrationTimeLimit)
struct AppProcessesTests {
    private let space = AppScope.space(SpaceID())

    private func snapshot(_ apps: AppProcesses, _ key: AppKey) async -> AppProcessSnapshot? {
        await apps.snapshots()[key]
    }

    /// The pid a command printed as "child <pid>".
    private func child(_ apps: AppProcesses, _ key: AppKey) async throws -> pid_t {
        var found: pid_t?
        try await eventually("the command to print its child") {
            found = await apps.lines(key, tail: 50).lazy.compactMap { line in
                line.hasPrefix("child ") ? pid_t(line.dropFirst(6)) : nil
            }.first
            return found != nil
        }
        return try #require(found)
    }

    private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    private func parent(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// A command whose background job loses its shell at once, while the app runs on.
    private static let orphaning = "(sleep 300 & echo \"child $!\"); sleep 300; true"

    /// The login shell's own, and bash's: an interactive bash (a Mac whose login shell is bash, and CI's)
    /// runs each job in a group of its own, out of reach of the app's group.
    static let launchers: [[String]?] = [nil, ["/bin/bash", "--norc", "-ic"]]

    @Test(arguments: launchers)
    func runCapturesOutputAndStopEndsTheWholeGroup(launcher: [String]?) async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses(grace: 0.5)
        if let launcher { apps.setLauncher(launcher) }
        let key = AppKey(scope: space, name: "Web app")
        // The child ignores SIGTERM: only the SIGKILL after the grace period ends it.
        let command = "/bin/bash -c 'trap \"\" TERM; while :; do sleep 1; done' & echo \"child $!\"; pwd; echo 'ready on http://localhost:4321'; wait"
        apps.start(key, command: command, directory: dir.path)
        let pid = try await child(apps, key)
        #expect(alive(pid))
        try await eventually("the app to read as running, on its port") {
            let state = await snapshot(apps, key)
            return state?.status == .running && state?.port == 4321
        }
        #expect(getsid(pid) != getsid(0))
        let lines = await apps.lines(key, tail: 50)
        #expect(lines.contains { $0.hasSuffix(dir.lastPathComponent) }, "it runs in its folder: \(lines)")
        #expect(lines.contains("ready on http://localhost:4321"))

        apps.stop(key)
        try await eventually("the app to end") {
            if case .exited? = await snapshot(apps, key)?.status { return true }
            return false
        }
        try await eventually("the child that ignored SIGTERM to end too") { !alive(pid) }
    }

    @Test(arguments: launchers)
    func stopEndsAJobWhoseShellIsGone(launcher: [String]?) async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses(grace: 0.5)
        if let launcher { apps.setLauncher(launcher) }
        let stopped = AppKey(scope: .mac, name: "Stopped"), kept = AppKey(scope: space, name: "Kept")
        defer { apps.stopAll(grace: 0.1) }
        apps.start(stopped, command: Self.orphaning, directory: dir.path)
        apps.start(kept, command: Self.orphaning, directory: dir.path)
        let orphan = try await child(apps, stopped)
        defer { kill(orphan, SIGKILL) }
        let other = try await child(apps, kept)
        defer { kill(other, SIGKILL) }
        try await eventually("both jobs to lose their shells") { parent(orphan) == 1 && parent(other) == 1 }

        apps.stop(stopped)
        try await eventually("the stopped app's job to end") { !alive(orphan) }
        #expect(alive(other), "stopping one app leaves another's jobs")
    }

    @Test(arguments: launchers)
    func quittingEndsAJobWhoseShellIsGone(launcher: [String]?) async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses()
        if let launcher { apps.setLauncher(launcher) }
        let key = AppKey(scope: .mac, name: "Web app")
        defer { apps.stopAll(grace: 0.1) }
        apps.start(key, command: Self.orphaning, directory: dir.path)
        let orphan = try await child(apps, key)
        defer { kill(orphan, SIGKILL) }
        try await eventually("the job to lose its shell") { parent(orphan) == 1 }
        apps.stopAll(grace: 0.5)
        // Held as a real quit leaves it: only what `stopAll` sent may end the job.
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        apps.snapshots { _ in release.wait() }
        try await eventually("the job to end") { !alive(orphan) }
    }

    /// A command whose last act is to start a server in the background, under a shell that gives the job a group of its own.
    @Test func aCommandThatEndsByItselfLeavesItsBackgroundJobUntilItRunsAgain() async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses()
        apps.setLauncher(["/bin/bash", "--norc", "-ic"])
        let key = AppKey(scope: .mac, name: "Web app")
        apps.start(key, command: "sleep 300 & echo \"child $!\"", directory: dir.path)
        let job = try await child(apps, key)
        defer { kill(job, SIGKILL) }
        // What ends with the app is signalled before it reads as exited.
        try await eventually("the app to exit") { await snapshot(apps, key)?.status == .exited(0) }
        try #require(getpgid(job) == job, "the shell gave the job its own group")
        #expect(alive(job))

        apps.start(key, command: "sleep 300 & echo \"child $!\"", directory: dir.path)
        try await eventually("the last run's job to end") { !alive(job) }
        let next = try await child(apps, key)
        defer { kill(next, SIGKILL) }
        try await eventually("the app to exit again") { await snapshot(apps, key)?.status == .exited(0) }
        #expect(alive(next))
    }

    @Test func anExitIsSeenWithItsCode() async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses()
        let key = AppKey(scope: .mac, name: "Worker")
        apps.start(key, command: "echo bye; exit 3", directory: dir.path)
        try await eventually("the app to exit") { await snapshot(apps, key)?.status == .exited(3) }
        #expect(await apps.lines(key, tail: 10).contains("bye"))
        // It starts again.
        apps.start(key, command: "sleep 30", directory: dir.path)
        try await eventually("it to run again") { await snapshot(apps, key)?.status.isLive == true }
        apps.stop(key)
        try await eventually("it to stop") { await snapshot(apps, key)?.status.isLive == false }
    }

    @Test func aFolderThatIsGoneFailsToStart() async throws {
        let apps = AppProcesses()
        let key = AppKey(scope: .mac, name: "Worker")
        apps.start(key, command: "true", directory: "/nonexistent/acme-web")
        try await eventually("the failure") {
            if case .failed(let why)? = await snapshot(apps, key)?.status { return why.contains("doesn’t exist") }
            return false
        }
    }

    @Test func twoSpacesAppsOfOneNameStayApart() async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses(grace: 0.5)
        let payments = AppKey(scope: .space(SpaceID()), name: "Web app")
        let ledger = AppKey(scope: .space(SpaceID()), name: "Web app")
        apps.start(payments, command: "echo payments; sleep 30", directory: dir.path)
        apps.start(ledger, command: "echo ledger; sleep 30", directory: dir.path)
        try await eventually("both to print") {
            let (p, l) = (await apps.lines(payments, tail: 5), await apps.lines(ledger, tail: 5))
            return p == ["payments"] && l == ["ledger"]
        }
        apps.stop(payments)
        try await eventually("payments to stop") { await snapshot(apps, payments)?.status.isLive == false }
        #expect(await snapshot(apps, ledger)?.status.isLive == true, "stopping one space's app leaves the other's")
        apps.stop(ledger)
    }

    @Test(arguments: launchers)
    func quittingStopsEveryAppAndRunsNoMore(launcher: [String]?) async throws {
        let dir = try makeScratchDirectory("apps")
        let apps = AppProcesses()
        if let launcher { apps.setLauncher(launcher) }
        let one = AppKey(scope: .mac, name: "One"), two = AppKey(scope: space, name: "Two")
        apps.start(one, command: "sleep 300 & echo \"child $!\"; wait", directory: dir.path)
        apps.start(two, command: "sleep 300 & echo \"child $!\"; wait", directory: dir.path)
        let first = try await child(apps, one), second = try await child(apps, two)
        apps.stopAll(grace: 0.5)
        // A real quit ends this process next, so the queue is held: only what `stopAll` sent may end them.
        // It returns once SIGKILL is sent, and a killed process is gone a moment later.
        do {
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            apps.snapshots { _ in release.wait() }
            try await eventually("both apps' children to end") { !alive(first) && !alive(second) }
        }
        // Until its exit is seen, starting an app answers with the one that is ending, not with the refusal.
        try await eventually("both apps to read as ended") {
            await apps.snapshots().values.allSatisfy { !$0.status.isLive }
        }
        apps.start(one, command: "sleep 300", directory: dir.path)
        try await eventually("a start after quitting to be refused") {
            if case .failed? = await snapshot(apps, one)?.status { return true }
            return false
        }
    }

    @Test func outputIsPlainAndNamesItsPort() {
        #expect(AppProcesses.stripANSI("\u{1B}[32m✓\u{1B}[0m Ready in \u{1B}[1m1.2s\u{1B}[22m") == "✓ Ready in 1.2s")
        #expect(AppProcesses.port(in: "  - Local:   http://localhost:3000") == 3000)
        #expect(AppProcesses.port(in: "Listening on port 8080") == 8080)
        #expect(AppProcesses.port(in: "compiled 42 modules") == nil)
    }
}
