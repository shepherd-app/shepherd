import Darwin
import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Bounded catalog and skills commands", .integrationTimeLimit)
struct BoundedCommandTests {
    /// The fixture arms a watchdog before publishing either PID. Even a broken timeout runner
    /// cannot leave its group around indefinitely; defer is the second cleanup boundary.
    private func script(in dir: URL, mode: String) throws -> URL {
        let file = dir.appendingPathComponent("fixture.sh")
        let body = """
        #!/bin/bash
        trap '' TERM
        pgid=$(/bin/ps -o pgid= -p $$ | /usr/bin/tr -d ' ')
        # Never arm group cleanup if a regressed runner inherited the test's process group.
        if [ "$pgid" = "\(getpgrp())" ]; then exit 99; fi
        /bin/bash -c 'trap - TERM; sleep 12; kill -KILL -- -'"$pgid" >/dev/null 2>&1 &
        echo "$pgid" > '\(dir.path)/group'
        echo $$ > '\(dir.path)/leader'
        if [ '\(mode)' = burst ]; then
          /usr/bin/head -c 200000 /dev/zero >&2
          printf 'provider model context thinking\\nfixture model 64K no\\n'
          exit 0
        fi
        if [ '\(mode)' = closedPipes ]; then exec >/dev/null 2>&1; fi
        /bin/bash -c 'trap "" TERM; echo $$ > "$1"; while :; do sleep 1; done' fixture '\(dir.path)/helper' &
        if [ '\(mode)' = leaderExit ]; then
          while [ ! -f '\(dir.path)/helper' ]; do sleep 0.01; done
          exit 0
        fi
        while :; do sleep 1; done
        """
        try body.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    private func pids(_ dir: URL) -> [pid_t] {
        ["leader", "helper"].compactMap { name in
            (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }

    private func cleanup(_ dir: URL) {
        if let text = try? String(contentsOf: dir.appendingPathComponent("group"), encoding: .utf8),
           let group = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) { kill(-group, SIGKILL) }
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func concurrentLaunchesShareOneCatalogQueryUntilInputsChange() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = PiHome(directory: dir, engine: PiEngine(command: [], packageDirectory: nil, version: nil,
                                                         node: .executable("/usr/bin/false")))
        let calls = dir.appendingPathComponent("queries")
        let settings = dir.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: home.launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        echo query >> queries
        printf 'provider model context thinking\\nfixture model 64K no\\n'
        """
        try script.write(to: home.launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.launcher.path)
        let catalog = PiModelCatalog(home: home, timeout: 5) {
            if !FileManager.default.fileExists(atPath: settings.path) { try? Data("{}".utf8).write(to: settings) }
            return true
        }
        await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 { group.addTask { catalog.modelIDs() } }
            for await ids in group { #expect(ids == ["fixture/model"]) }
        }
        #expect(try String(contentsOf: calls, encoding: .utf8) == "query\n")
        try Data("{}".utf8).write(to: dir.appendingPathComponent("models.json"))
        #expect(catalog.modelIDs() == ["fixture/model"])
        catalog.invalidate()
        #expect(catalog.modelIDs() == ["fixture/model"])
        #expect(try String(contentsOf: calls, encoding: .utf8) == "query\nquery\nquery\n")

        try "#!/bin/sh\necho failed >> queries\nexit 1\n".write(to: home.launcher, atomically: false, encoding: .utf8)
        catalog.invalidate()
        await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 { group.addTask { catalog.modelIDs() } }
            for await ids in group { #expect(ids.isEmpty) }
        }
        #expect(try String(contentsOf: calls, encoding: .utf8) == "query\nquery\nquery\nfailed\n")
        catalog.invalidate()
        #expect(catalog.modelIDs().isEmpty)
        #expect(try String(contentsOf: calls, encoding: .utf8) == "query\nquery\nquery\nfailed\nfailed\n")
    }

    @Test func catalogDrainsStderrAndReturnsTheRealListing() throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: "burst")
        let home = PiHome(directory: dir.appendingPathComponent("pi"), engine: PiEngine(
            command: [executable.path], packageDirectory: nil, version: nil, node: .executable("/usr/bin/false")))
        try FileManager.default.createDirectory(at: home.launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: executable, to: home.launcher)
        let catalog = PiModelCatalog(home: home, timeout: 5, ready: { true })
        #expect(catalog.modelIDs() == ["fixture/model"])
        #expect(catalog.listing().failedHarnesses == nil)
    }

    @Test(arguments: ["hang", "closedPipes", "leaderExit"])
    func catalogFailureIsBoundedAndLeavesNoOwnedHelpers(mode: String) async throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: mode)
        let home = PiHome(directory: dir.appendingPathComponent("pi"), engine: PiEngine(
            command: [executable.path], packageDirectory: nil, version: nil, node: .executable("/usr/bin/false")))
        try FileManager.default.createDirectory(at: home.launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: executable, to: home.launcher)
        try Data(#"{"providers":{"fallback":{"models":[{"id":"configured"}]}}}"#.utf8)
            .write(to: home.directory.appendingPathComponent("models.json"))
        let catalog = PiModelCatalog(home: home, timeout: 1, ready: { true })
        let clock = ContinuousClock(), start = ContinuousClock.now
        #expect(catalog.entriesOrConfigured().map(\.id) == ["fallback/configured"])
        // A pi that exits cleanly has answered; one that doesn't finish has not.
        if mode != "leaderExit" { #expect(catalog.listing().failedHarnesses == ["pi"], "a list pi couldn't give is not a sign-out") }
        #expect(clock.now - start < .seconds(6))
        let owned = pids(dir)
        #expect(owned.count == 2)
        try await eventually("catalog leader and helper to exit") { owned.allSatisfy { kill($0, 0) != 0 } }
    }

    @Test(arguments: ["hang", "closedPipes", "leaderExit"])
    func skillsGitBoundsExitAndInheritedPipesAndAllowsTheNextCommand(mode: String) async throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: mode)
        // A git shell alias stays entirely local and execs the controlled fixture.
        let clock = ContinuousClock(), start = ContinuousClock.now
        if mode == "leaderExit" {
            #expect(try SkillsGit.run(["-c", "alias.fixture=!exec '\(executable.path)'", "fixture"], in: dir, timeout: 1).isEmpty)
        } else {
            #expect(throws: SkillsGit.Failure.self) {
                try SkillsGit.run(["-c", "alias.fixture=!exec '\(executable.path)'", "fixture"], in: dir, timeout: 1)
            }
        }
        #expect(clock.now - start < .seconds(6))
        let owned = pids(dir)
        #expect(owned.count == 2)
        try await eventually("git helper processes to exit") { owned.allSatisfy { kill($0, 0) != 0 } }
        #expect(String(decoding: try SkillsGit.run(["--version"], in: dir, timeout: 1), as: UTF8.self).hasPrefix("git version"))
    }

    @Test(arguments: ["hang", "closedPipes", "leaderExit"])
    func changesCommandsBoundInheritedPipesAndCleanUpTheirHelpers(mode: String) async throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: mode)
        let start = ContinuousClock.now
        let output = ChangesService.run(executable.path, [], in: dir.path, timeout: 1)
        #expect(ContinuousClock.now - start < .seconds(6))
        #expect(output == (mode == "leaderExit" ? Data() : nil))
        let owned = pids(dir)
        #expect(owned.count == 2)
        try await eventually("Changes command helpers to exit") { owned.allSatisfy { kill($0, 0) != 0 } }
        #expect(ChangesService.run("/bin/sh", ["-c", "printf ready"], in: dir.path, timeout: 1) == Data("ready".utf8))
        #expect(ChangesService.run("/bin/sh", ["-c", "printf failure; exit 7"], in: dir.path, timeout: 1) == nil)
    }

    @Test func cancellationKillsTheCommandGroupWithoutWaitingForItsDeadline() async throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: "hang")
        let task = Task.detached { try BoundedCommand.run([executable.path], timeout: 60) }
        defer { task.cancel() }
        try await eventually("command and helper to start") { pids(dir).count == 2 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await eventually("cancelled command group to exit") { pids(dir).allSatisfy { kill($0, 0) != 0 } }
    }

    @Test func appTerminationKillsCommandsAndPermanentlyClosesTheLaunchGate() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario {
                let fixture = BoundedCommandTests(), dir = try makeScratchDirectory()
                defer { fixture.cleanup(dir) }
                let executable = try fixture.script(in: dir, mode: "hang")
                let task = Task.detached { try BoundedCommand.run([executable.path], timeout: 60) }
                defer { task.cancel() }
                try await eventually("command group to start") { fixture.pids(dir).count == 2 }
                BoundedCommand.stopForAppTermination()
                #expect(try await task.value.status != 0)
                #expect(throws: BoundedCommand.Failure.terminating) { try BoundedCommand.run(["/usr/bin/true"], timeout: 1) }
                try await eventually("app-owned command group to exit") { fixture.pids(dir).allSatisfy { kill($0, 0) != 0 } }
            }
        }
        expectScenarioCompleted(result)
    }

    /// A fake git that redraws 10 KB of checkout progress and then dies: the failure a person is
    /// shown is the `fatal:` line, not the progress (a full disk in `worktree add` looked like this).
    @Test func gitFailureSurfacesItsFatalLinePastTheProgress() throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let file = dir.appendingPathComponent("fake-git.sh")
        try """
        #!/bin/bash
        for i in $(seq 1 200); do printf 'Updating files:  %s%% (%s/4000)\r' "$i" "$i" >&2; done
        printf 'fatal: No space left on device\n' >&2
        exit 128
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)

        let failure = #expect(throws: SkillsGit.Failure.self) {
            try SkillsGit.run(["-c", "alias.fixture=!exec '\(file.path)'", "fixture"], in: dir, timeout: 5)
        }
        #expect(failure?.message == "No space left on device")
    }

    @Test func commandsStreamLargeInputAndPreserveExitErrors() throws {
        let input = Data(repeating: 65, count: 1 << 20)
        let echoed = try BoundedCommand.run(["/bin/cat"], input: input, timeout: 2)
        #expect(echoed.status == 0 && echoed.output == input)
        let failed = try BoundedCommand.run(["/bin/sh", "-c", "printf 'failure detail\\n' >&2; exit 7"], timeout: 1)
        #expect(failed.status == 7 && String(decoding: failed.errors, as: UTF8.self) == "failure detail\n")
    }

    /// With a minute between looks, only the exit itself can end these runs in time.
    @Test(arguments: [
        "printf done; exec >/dev/null 2>&1; sleep 0.2; exit 3", // both outputs close long before the exit
        "printf done; exec /bin/sh -c 'exec >/dev/null 2>&1; sleep 0.2; exit 3'", // the watch survives an exec
        "sleep 100 & printf done; exit 3", // a helper keeps the outputs open
    ])
    func theLeadersExitWakesTheWaiter(script: String) throws {
        let start = ContinuousClock.now
        let result = try BoundedCommand.run(["/bin/sh", "-c", script], directoryFD: nil, environment: [:],
                                            timeout: 90, outputLimit: 1024, idle: 60_000)
        #expect(ContinuousClock.now - start < .seconds(30))
        #expect(result.status == 3 && result.output == Data("done".utf8))
    }

    @Test func aLeaderThatExitedBeforeItIsWatchedIsNoticedAtOnce() throws {
        let start = ContinuousClock.now
        let result = try BoundedCommand.run(["/bin/sh", "-c", "printf done; exit 3"], directoryFD: nil, environment: [:],
                                            timeout: 90, outputLimit: 1024, idle: 60_000, didSpawn: { pid in
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        })
        #expect(ContinuousClock.now - start < .seconds(30))
        #expect(result.status == 3 && result.output == Data("done".utf8))
    }

    @Test func aSettlingExchangeLetsTheLeaderFinishButNeverPastItsBound() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = dir.appendingPathComponent("saved").path
        func run(_ script: String, settle: TimeInterval) throws -> BoundedCommand.Result {
            try BoundedCommand.run(["/bin/sh", "-c", script, "fixture", saved], directoryFD: nil, environment: [:],
                                   input: Data("go\n".utf8), timeout: 30, outputLimit: 1024,
                                   exchange: { _ in nil }, settle: settle)
        }
        let late = #"read -r line; echo granted; sleep 0.4; echo more; touch "$1"; exit 7"#
        // Unchanged without the option: the exchange ending stops the command at once.
        _ = try run(late, settle: 0)
        #expect(!FileManager.default.fileExists(atPath: saved))
        #expect(try run(late, settle: 20).status == 7)
        #expect(FileManager.default.fileExists(atPath: saved))
        let start = ContinuousClock.now
        #expect(try run(#"read -r line; echo granted; while :; do sleep 1; done"#, settle: 0.3).status == 0)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func aSettlingExchangeKeepsItsFullWindowPastTheCommandDeadline() throws {
        // The deadline bounds the wait for the answer; what the leader says while settling
        // afterwards is still evidence, even past the deadline.
        let result = try BoundedCommand.run(["/bin/sh", "-c", #"read -r line; echo reply; sleep 2; echo trailing"#],
                                            directoryFD: nil, environment: [:], input: Data("go\n".utf8),
                                            timeout: 1, outputLimit: 1024, exchange: { _ in nil }, settle: 10,
                                            strictExchange: true)
        #expect(result.status == 0)
        #expect(String(data: result.output, encoding: .utf8)?.contains("trailing") == true)
    }

    @Test func aSettlingExpiryDrainCapsContinuousStderr() throws {
        // A leader still logging past its bound must not hold the return past it.
        let start = ContinuousClock.now
        let result = try BoundedCommand.run(["/bin/sh", "-c", #"read -r line; echo reply; exec yes spam >&2"#],
                                            directoryFD: nil, environment: [:], input: Data("go\n".utf8),
                                            timeout: 30, outputLimit: 1024, exchange: { _ in nil }, settle: 0.5,
                                            strictExchange: true)
        #expect(result.status == 0)
        #expect(result.output == Data("reply\n".utf8))
        #expect(result.errors.count <= 64 << 10)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func anExpiryDrainWithoutStrictExchangeDiscardsSettleOutput() throws {
        // Without strictExchange the loop discards stdout during settle; the expiry
        // drain must do the same instead of enforcing the limit on it.
        let result = try BoundedCommand.run(["/bin/sh", "-c", #"read -r line; echo reply; exec yes more-stdout"#],
                                            directoryFD: nil, environment: [:], input: Data("go\n".utf8),
                                            timeout: 30, outputLimit: 16, exchange: { _ in nil }, settle: 0.5)
        #expect(result.status == 0)
        #expect(result.output == Data("reply\n".utf8))
    }

    @Test func aCancellableSettleYieldsToCancellationWhileADefaultOneDoesNot() async throws {
        // Reads drain trailing output with nothing left to save: cancelling must
        // release them at once instead of waiting out the window.
        func run(cancellable: Bool) async -> (Duration, Error?) {
            let start = ContinuousClock.now
            let task = Task {
                try BoundedCommand.run(["/bin/sh", "-c", #"read -r line; echo reply; sleep 30"#],
                                       directoryFD: nil, environment: [:], input: Data("go\n".utf8),
                                       timeout: 60, outputLimit: 1024, exchange: { _ in nil }, settle: 10,
                                       strictExchange: true, settleCancellable: cancellable)
            }
            try? await Task.sleep(for: .milliseconds(300))
            task.cancel()
            do {
                _ = try await task.value
                return (ContinuousClock.now - start, nil)
            } catch {
                return (ContinuousClock.now - start, error)
            }
        }
        let (fast, fastError) = await run(cancellable: true)
        #expect(fastError is CancellationError)
        #expect(fast < .seconds(8))
        let (slow, slowError) = await run(cancellable: false)
        #expect(slowError == nil)
        #expect(slow >= .seconds(9))
    }

    /// Its own process: descriptors and their limit belong to the whole process.
    @Test func everyWayARunEndsClosesItsDescriptorsAndNoSpareOneIsNeeded() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            await completingScenario {
                func open() -> [Int32] { (0..<4096).filter { fcntl($0, F_GETFD) >= 0 } }
                @Sendable func ends() async throws {
                    #expect(try BoundedCommand.run(["/bin/echo", "ok"], timeout: 30).output == Data("ok\n".utf8))
                    #expect(throws: BoundedCommand.Failure.outputTooLarge) {
                        try BoundedCommand.run(["/usr/bin/yes"], timeout: 30, outputLimit: 1024)
                    }
                    #expect(throws: BoundedCommand.Failure.timedOut) { try BoundedCommand.run(["/bin/sleep", "60"], timeout: 0.05) }
                    #expect(throws: BoundedCommand.Failure.spawn(ENOENT)) { try BoundedCommand.run(["/nonexistent"], timeout: 30) }
                    let cancelled = Task.detached { try BoundedCommand.run(["/bin/sleep", "60"], timeout: 60) }
                    cancelled.cancel()
                    await #expect(throws: CancellationError.self) { try await cancelled.value }
                }
                try await ends() // whatever the process opens once, it opens here
                let before = open()
                for _ in 0..<10 { try await ends() }
                #expect(open() == before)

                // Every descriptor below the lowered limit is taken, so the exit cannot be watched.
                let full: Int32 = 16
                var taken: [Int32] = []
                while taken.last ?? 0 < full { taken.append(dup(STDIN_FILENO)); try #require(taken.last != -1) }
                var limit = rlimit()
                #expect(getrlimit(RLIMIT_NOFILE, &limit) == 0)
                let usual = limit
                let unwatched = try BoundedCommand.run(["/bin/sh", "-c", "exec >/dev/null 2>&1; sleep 0.1; exit 3"], directoryFD: nil,
                                                       environment: [:], timeout: 30, outputLimit: 1024, didSpawn: { _ in
                    var none = usual
                    none.rlim_cur = rlim_t(full)
                    #expect(setrlimit(RLIMIT_NOFILE, &none) == 0)
                    #expect(kqueue() == -1 && errno == EMFILE)
                })
                #expect(setrlimit(RLIMIT_NOFILE, &limit) == 0)
                for fd in taken { close(fd) }
                #expect(unwatched.status == 3)
                #expect(open() == before)
            }
        }
        expectScenarioCompleted(result)
    }

    @Test func blockedInputAndOutputOverflowAlsoStopTheirOwnedProcess() async throws {
        let dir = try makeScratchDirectory()
        defer { cleanup(dir) }
        let executable = try script(in: dir, mode: "hang")
        #expect(throws: BoundedCommand.Failure.timedOut) {
            try BoundedCommand.run([executable.path], input: Data(repeating: 65, count: 1 << 20), timeout: 1)
        }
        let owned = pids(dir)
        try await eventually("blocked-input processes to exit") { owned.allSatisfy { kill($0, 0) != 0 } }
        #expect(throws: BoundedCommand.Failure.outputTooLarge) {
            try BoundedCommand.run(["/usr/bin/yes"], timeout: 1, outputLimit: 1024)
        }
    }
}
