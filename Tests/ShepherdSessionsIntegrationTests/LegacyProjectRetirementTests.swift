import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// Retired logical Projects, on a real server restarted over a real scratch workspace: the old records
/// are held out of everything that runs, and retain their original JSON values through ordinary writes.
@Suite("C-RETIRE", .integrationTimeLimit)
struct LegacyProjectRetirementTests {
    typealias Pair = (agent: Agent, tab: ShepherdCore.Tab)

    /// A saved workspace with active, paused, receipt-only and automated Project work, and ordinary
    /// threads in the very folder those Projects used.
    struct Seed {
        let shared = Space(name: "web", path: "/tmp/legacy-web")
        let hidden = Space(name: "Projects", path: "~", hidden: true, holdsProjects: true)
        let projectID = ProjectID()
        let personal: Pair, sibling: Pair, coordinator: Pair, worker: Pair, receiptWorker: Pair
        let owned: Automation, ordinary: Automation
        let document: [String: Any]

        var frozenAgents: [String] { [coordinator, worker, receiptWorker].map { $0.agent.id.rawValue } }

        static func pair(in space: Space, name: String) -> Pair {
            let id = AgentID()
            let pane = LeafPane(cwd: space.path, agentID: id)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            return (Agent(id: id, name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id), tab)
        }

        init() throws {
            personal = Self.pair(in: shared, name: "Personal")
            sibling = Self.pair(in: shared, name: "Same folder")
            var coordinator = Self.pair(in: hidden, name: "Coordinator")
            coordinator.agent.coordinatorFor = projectID
            var worker = Self.pair(in: shared, name: "Worker")
            worker.agent.projectWorkerFor = projectID
            receiptWorker = Self.pair(in: shared, name: "Receipt worker")
            owned = Automation(name: "Project watch", prompt: "Check", cwd: shared.path, projectID: projectID)
            ordinary = Automation(name: "Ordinary watch", prompt: "Check", cwd: shared.path)
            self.coordinator = coordinator; self.worker = worker
            let threads = [personal, sibling, coordinator, worker, receiptWorker]
            let state = ShepherdState(spaces: [shared, hidden], tabs: threads.map(\.tab), agents: threads.map(\.agent),
                                      automations: [owned, ordinary])
            guard var document = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            document["projects"] = [[
                "id": projectID.rawValue, "name": "Old", "coordinatorAgentID": coordinator.agent.id.rawValue, "revision": 3,
                "paused": true, "futureProjectField": ["kept": [1, 2.5]],
                "tasks": [["workerAgentID": worker.agent.id.rawValue, "phase": "running"]],
            ] as [String: Any]]
            document["projectExecutions"] = [[
                "key": ["projectID": projectID.rawValue, "operationID": UUID().uuidString],
                "assignment": ["reservedWorkerID": receiptWorker.agent.id.rawValue], "phase": "sent", "futureReceiptField": "kept",
            ] as [String: Any]]
            document["missions"] = [["id": "ancient"]]
            self.document = document
        }

        /// Everything the retired records are, as the file holds it now.
        func frozenView(_ data: Data) throws -> NSDictionary {
            let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            func records(_ key: String, _ ids: [String]) -> [String: Any] {
                var found: [String: Any] = [:]
                for case let record as [String: Any] in saved[key] as? [Any] ?? [] {
                    if let id = record["id"] as? String, ids.contains(id) { found[id] = record }
                }
                return found
            }
            let view: [String: Any] = [
                "agents": records("agents", frozenAgents),
                "tabs": records("tabs", [coordinator, worker, receiptWorker].map { $0.tab.id.rawValue }),
                "spaces": records("spaces", [hidden.id.rawValue]),
                "automations": records("automations", [owned.id.rawValue]),
                "projects": saved["projects"] as Any, "projectExecutions": saved["projectExecutions"] as Any,
                "missions": saved["missions"] as Any,
            ]
            return view as NSDictionary
        }
    }

    final class Host {
        let dir: URL
        let server: SessionServer
        var stateURL: URL { dir.appendingPathComponent("state.json") }

        init(dir: URL, retires: Bool = true) throws {
            self.dir = dir
            server = SessionServer(socketPath: dir.appendingPathComponent("s.sock").path, stateURL: dir.appendingPathComponent("state.json"),
                                   modelCatalog: { ScratchServer.standInModels },
                                   skillsDirectory: dir.appendingPathComponent("agent-skills", isDirectory: true), piSkills: .off,
                                   triggerSource: ScratchServer.noGitHub, forgeRunner: ScratchServer.noForge,
                                   retiresLogicalProjects: retires)
            server.extensionPeerCheck = { _, _ in true }
            try server.start()
        }
        func stop() { server.stop() }
    }

    /// The Project folder and history files nothing may open for writing, as a name → digest listing.
    private func untouched(_ dir: URL) throws -> [String: String] {
        var found: [String: String] = [:]
        let walk = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in walk {
            let name = url.path.replacingOccurrences(of: dir.path + "/", with: "")
            guard name.hasPrefix("logical-projects") || name.hasPrefix("project-history") else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { found[name] = "dir"; continue }
            found[name] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        return found
    }

    private func seeded() throws -> (dir: URL, seed: Seed, original: Data, files: [String: String]) {
        let dir = try makeScratchDirectory("srv")
        let seed = try Seed()
        try JSONSerialization.data(withJSONObject: seed.document).write(to: dir.appendingPathComponent("state.json"))
        let folder = dir.appendingPathComponent("logical-projects/\(seed.projectID.rawValue)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("owner notes".utf8).write(to: folder.appendingPathComponent("note.txt"))
        // Not a database: anything that opened it for writing would fail or rewrite it.
        try Data("not a sqlite database".utf8).write(to: dir.appendingPathComponent("project-history.sqlite"))
        return (dir, seed, try Data(contentsOf: dir.appendingPathComponent("state.json")), try untouched(dir))
    }

    @Test func retiringProjectsDoesNotOptIntoOrchestrators() throws {
        let dir = try makeScratchDirectory("retired-default")
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SessionServer(socketPath: dir.appendingPathComponent("s.sock").path,
                                   stateURL: dir.appendingPathComponent("state.json"))
        try server.start()
        defer { server.stop() }
        #expect(server.retiresLogicalProjects)
        #expect(!server.queue.sync { server.orchestratorsAvailable })
    }

    @Test func aRestartedHostServesNoProjectAndKeepsEveryRecordThroughUnrelatedWrites() async throws {
        let (dir, seed, original, files) = try seeded()
        defer { try? FileManager.default.removeItem(at: dir) }

        var expected: Set<String> = [seed.personal.agent.id.rawValue, seed.sibling.agent.id.rawValue]
        for launch in 1...2 {
            let host = try Host(dir: dir)
            defer { host.stop() }
            let state = host.server.state
            #expect(Set(state.agents.map(\.id.rawValue)) == expected)
            #expect(state.spaces.map(\.id) == [seed.shared.id])
            #expect(state.automations == [seed.ordinary])
            #expect(state.projects.isEmpty && state.projectExecutions.isEmpty)
            #expect(!state.agents.contains { $0.coordinatorFor != nil || $0.projectWorkerFor != nil || $0.executionFor != nil })
            #expect(!state.agents.contains { seed.frozenAgents.contains($0.id.rawValue) })
            // Startup did not rewrite the file, wake a Project or open its history.
            if launch == 1 { #expect(try Data(contentsOf: host.stateURL) == original) }

            // A person's ordinary work, in the folder the old Projects used.
            try await host.server.renameAgent(seed.personal.agent.id, to: "Renamed \(launch)")
            try await host.server.mutateStateOffQueue { $0.spaces[0].name = "web \(launch)" }
            let extra = Seed.pair(in: seed.shared, name: "New thread \(launch)")
            try await host.server.addAgent(extra.agent, withTab: extra.tab)
            expected.insert(extra.agent.id.rawValue)
            #expect(host.server.state.agents.contains { $0.name == "Renamed \(launch)" })

            let saved = try Data(contentsOf: host.stateURL)
            #expect(try seed.frozenView(saved) == seed.frozenView(original))
            #expect(try untouched(dir) == files)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(leftovers.allSatisfy { !$0.hasPrefix(".logical-project-state-") && !$0.hasPrefix("state.json.recovery-") })
        }
    }

    @Test func aLateProjectRequestIsRefusedWithoutSideEffects() async throws {
        let (dir, seed, original, files) = try seeded()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try Host(dir: dir)
        defer { host.stop() }
        let key = ProjectExecutionKey(ownerID: UUID(), projectID: seed.projectID, operationID: UUID())

        // The old setting cannot turn the feature back on.
        host.server.setProjectsEnabled(true)
        await #expect(throws: (any Error).self) { _ = try await host.server.logicalProjects(.list) }
        await #expect(throws: (any Error).self) {
            _ = try await host.server.logicalProjects(.create(projectID: ProjectID(), name: "Late", goal: ""))
        }
        await #expect(throws: (any Error).self) { _ = try await host.server.projectExecution(.cancel(key: key)) }
        await #expect(throws: (any Error).self) { _ = try await host.server.projectExecution(.snapshot(key: key, watch: false)) }
        await #expect(throws: (any Error).self) {
            _ = try await host.server.projectRuntime(seed.projectID, expectedRevision: 3, request: .read)
        }
        await #expect(throws: (any Error).self) { try await host.server.projectHistoryRead { _ in } }

        #expect(host.server.state.projects.isEmpty && host.server.state.projectExecutions.isEmpty)
        // An ordinary write afterwards still preserves the retired records, and the refused cancel left no tombstone.
        try await host.server.renameAgent(seed.sibling.agent.id, to: "Still works")
        let saved = try Data(contentsOf: host.stateURL)
        #expect(try seed.frozenView(saved) == seed.frozenView(original))
        #expect(try untouched(dir) == files)
    }

    @Test func aRetiredHostOffersNoLogicalProjectCapability() throws {
        #expect(SessionServer.logicalProjectCapabilities.contains(RemoteProtocol.logicalProjectsCapability))
        #expect(SessionServer.logicalProjectCapabilities.contains(RemoteProtocol.projectExecutionCapability))
        // `projects.v1` is the Space-level project feature, which stays.
        #expect(!SessionServer.logicalProjectCapabilities.contains(RemoteProtocol.projectsCapability))
        #expect(!SessionServer.logicalProjectCapabilities.contains(RemoteProtocol.projectsV2Capability))
    }
}
