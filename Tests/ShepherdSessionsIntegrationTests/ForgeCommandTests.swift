import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

/// The runner Issues & PRs uses outside tests (`ForgeService.gh`), on /usr/bin/git with an alias that
/// runs a local script. gh and the network never run.
@Suite("Forge commands", .integrationTimeLimit)
struct ForgeCommandTests {
    /// Every command waits for a file the test writes, so the queue is seen full: exactly its limit
    /// run, the rest wait, and async work still gets a thread.
    @Test func commandsBeyondTheLimitWaitTheirTurnAndAllFinish() async throws {
        let root = try makeScratchDirectory("forge-commands")
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("log"), go = root.appendingPathComponent("go")
        let script = root.appendingPathComponent("hold.sh")
        try """
            echo start >> '\(log.path)'
            while [ ! -f '\(go.path)' ]; do sleep 0.02; done
            cat
            echo end >> '\(log.path)'
            exit 3
            """.write(to: script, atomically: true, encoding: .utf8)
        @Sendable func lines() -> [Substring] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n") }

        let limit = ForgeService.commands.maxConcurrentOperationCount
        let total = limit * 2 + 4
        let tasks = (0..<total).map { index in
            Task {
                await ForgeService.gh(ForgeCommand(["git", "-c", "alias.hold=!/bin/sh '\(script.path)'", "hold"], input: Data("\(index)".utf8)))
            }
        }
        // A cancelled caller's command still runs and answers, as it always has.
        tasks[0].cancel()
        defer { try? Data().write(to: go) }
        try await eventually("the queue is full and the rest wait") {
            ForgeService.commands.operationCount >= total && lines().count >= limit
        }
        #expect(lines().count == limit)
        try Data().write(to: go)

        for (index, task) in tasks.enumerated() {
            let output = await task.value
            #expect(output.status == 3 && output.output == Data("\(index)".utf8), "\(index): \(output.errors)")
        }
        var running = 0, peak = 0
        for line in lines() {
            running += line == "start" ? 1 : -1
            peak = max(peak, running)
        }
        #expect(lines().count == total * 2 && peak == limit)
    }

    @Test func anUnknownToolIsNotFound() async {
        let output = await ForgeService.gh(ForgeCommand(["shepherd-no-such-tool"]))
        #expect(output.status == 127 && output.errors == "shepherd-no-such-tool: command not found")
    }
}
