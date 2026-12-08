import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions
import ShepherdTestSupport

/// A Goal loop's metric read by the server's trigger clock with a real command in the loop's
/// folder: the reading, or the gap a bad one leaves, lands in the loop's own files.
@Suite("Loop metrics on the server", .integrationTimeLimit)
struct LoopMetricServerTests {
    @Test func theTriggerClockReadsACommandIntoTheLoopsFiles() async throws {
        // GitHub is never read; the metric runs as the host runs it.
        var source = ScratchServer.noGitHub
        source.readMetric = { metric, directory throws(AutomationTriggers.SourceError) in
            do { return try await LoopMetrics.read(metric, directory: directory) } catch {
                throw AutomationTriggers.SourceError("\(error)", permanent: false)
            }
        }
        let host = try ScratchServer(triggerSource: source)
        defer { host.stop() }
        let server = host.server
        let folder = try makeScratchDirectory("repo")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("#!/bin/sh\necho 'warming up'\necho '{\"value\": 412}'\n".utf8).write(to: folder.appendingPathComponent("bench.sh"))

        func loop(_ name: String, _ command: String) -> Automation {
            var automation = Automation(name: name, prompt: "make it fast", cwd: folder.path, enabled: true)
            // No slip trigger: the reading starts no cycle here.
            automation.loop = LoopSpec(goal: "p95 under 300 ms",
                                       metric: LoopMetricSpec(source: .command(command), unit: "ms", target: 300), onSlip: false)
            return automation
        }
        let latency = loop("Checkout latency", "sh bench.sh")
        let broken = loop("Broken bench", "echo 'all good'")
        try await host.seed(ShepherdState(automations: [latency, broken]))
        await MainActor.run {
            server.serveAutomations(server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: {
                AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                           worktreeFetchBeforeCreate: false, projectsEnabled: false, loopsEnabled: true)
            }))
        }

        try await eventually("both loops read") { @Sendable in
            await server.automationTriggers.tick()
            return await server.enqueueValue {
                !server.loopStore.readings(latency.id).isEmpty && !server.loopStore.readings(broken.id).isEmpty
            }
        }
        let (readings, journal, gaps) = await server.enqueueValue {
            (server.loopStore.readings(latency.id), server.loopStore.journal(latency.id, limit: 10).entries, server.loopStore.readings(broken.id))
        }
        #expect(readings.map(\.value) == [412])
        #expect(journal.map(\.text) == ["Started at 412 ms, target 300 ms"])
        #expect(gaps.map(\.value) == [nil] && gaps.first?.failure == "The metric's command printed no number on its last line.")

        // On disk, where the next launch reads it.
        server.loopStore.flush()
        let file = server.supportDirectory.appendingPathComponent("loops/\(latency.id.rawValue)/readings.jsonl")
        let saved = try JSONDecoder().decode(LoopReading.self, from: Data(contentsOf: file))
        #expect(saved.value == 412)
    }
}
