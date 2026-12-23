#if SHEPHERD_MANAGED_ENGINES
import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

@Suite(.integrationTimeLimit)
struct ManagedHarnessOfferTests {
    private func activate(_ version: String, in dir: URL, model: String) throws {
        let root = dir.appendingPathComponent("harnesses/kestrel")
        let helpers = root.appendingPathComponent("versions/\(version)/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let script = helpers.appendingPathComponent("kestrel")
        try """
        #!/bin/sh
        if [ "$2" = --list-models ]; then
          echo '{"models":[{"provider":"anthropic","id":"\(model)"}]}'
          exit 0
        fi
        echo "$SHEPHERD_MODEL" > '\(dir.path)/started'
        exec /usr/bin/env python3 '\(StubPi.path)'

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try Data("{\"active\":\"\(version)\"}".utf8).write(to: root.appendingPathComponent("current.json"), options: .atomic)
    }

    @Test func onboardingWhileServingSelectsOnlyInstalledEngines() async throws {
        let dir = try makeScratchDirectory("managed-host")
        let pi = PiSetup(engine: .managed(root: dir.appendingPathComponent("harnesses")), home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let host = try ScratchServer(dir: dir, modelCatalog: {
            Issue.record("Asked for Pi models without a Pi installation")
            return ScratchServer.standInModels
        }, pi: pi)
        defer { host.stop() }
        let server = host.server
        let space = Space(name: "Fixture", path: dir.path)
        try await server.addSpace(space)
        func config() -> NewAgentConfig { NewAgentConfig(spaceID: space.id, workingDirectory: dir.path, thinking: .off) }
        try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
        try Data(#"{"defaultProvider":"old","defaultModel":"stale"}"#.utf8).write(to: pi.files.settings)
        try Data(#"{"providers":{"old":{"models":[{"id":"stale"}]}}}"#.utf8).write(to: pi.home.appendingPathComponent("models.json"))
        #expect(pi.catalog.listing().defaultModel == nil && pi.catalog.entriesOrConfigured().isEmpty)
        #expect(!pi.catalog.refresh())
        let none = server.offeredModels()
        #expect(none.enabledHarnesses == [] && none.forNewThreads.models.isEmpty && none.defaultModel == nil)
        let harness = try #require(server.harnesses[.kestrel])
        #expect(server.harnessOffer.models(of: harness).models.isEmpty)
        await #expect(throws: AgentStartFailure.self) {
            try await server.startNewAgent(config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        }
        #expect(server.state.agents.isEmpty)

        try activate("1.0.0", in: dir, model: "first")
        let installed = server.offeredModels()
        #expect(installed.models.isEmpty && installed.enabledHarnesses == ["kestrel"])
        #expect(installed.forNewThreads.models == ["kestrel:anthropic/first"])
        #expect(installed.forNewThreads.defaultModel == "kestrel:anthropic/first")
        await #expect(throws: AgentStartFailure.self) { try await server.spawnModel("pi:anthropic/first").get() }
        try activate("1.1.0", in: dir, model: "second")
        #expect(server.offeredModels().forNewThreads.defaultModel == "kestrel:anthropic/second")
        try activate("1.1.0", in: dir, model: "signed-in")
        server.harnessInstallationChanged()
        #expect(server.offeredModels().forNewThreads.defaultModel == "kestrel:anthropic/signed-in")

        server.setHarnesses(["pi": true, "kestrel": false])
        #expect(server.offeredModels().enabledHarnesses == [])
        await #expect(throws: AgentStartFailure.self) {
            try await server.startNewAgent(config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        }
        #expect(server.state.agents.isEmpty)
        server.setHarnesses(["kestrel": true])
        let id = try await server.startNewAgent(config(), launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        let agent = try #require(server.state.agents.first { $0.id == id })
        #expect(agent.engine == .kestrel && agent.model == "anthropic/signed-in")
        try await eventually("managed Kestrel command started") {
            (try? String(contentsOf: dir.appendingPathComponent("started"), encoding: .utf8)) == "anthropic/signed-in\n"
        }

        // Turning Antigravity on beside Kestrel moves no unpinned thread to it; alone, it is the default.
        let agy = dir.appendingPathComponent("agy")
        _ = try StubAgy(installedIn: agy)
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: agy), loginPath: { ProcessInfo.processInfo.environment["PATH"] },
                                             verify: { _ in })
        discovery.refresh()
        server.harnesses[.antigravity] = AntigravityHarness(home: dir.appendingPathComponent("antigravity"), discovery: discovery,
                                                            catalog: AntigravityModelCache())
        server.harnessOffer.antigravity = discovery
        server.setHarnesses(["kestrel": true, "antigravity": true])
        #expect(server.enabledHarnesses == [.kestrel, .antigravity])
        #expect(try await server.spawnModel(nil).get() == "kestrel:anthropic/signed-in")
        #expect(server.offeredModels().forNewThreads.defaultModel == "kestrel:anthropic/signed-in")
        server.setHarnesses(["kestrel": false, "antigravity": true])
        #expect(try await server.spawnModel(nil).get() == "antigravity:google/gemini-pro")
        #expect(server.offeredModels().forNewThreads.defaultModel == "antigravity:google/gemini-pro")
    }
}
#endif
