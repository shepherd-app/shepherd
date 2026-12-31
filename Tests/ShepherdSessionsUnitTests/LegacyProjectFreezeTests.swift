import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// A saved workspace that holds retired logical-Project records beside ordinary work in the same folder.
struct LegacyWorkspace {
    typealias Pair = (agent: Agent, tab: Tab)
    let shared = Space(name: "web", path: "/tmp/legacy-web")
    let hidden = Space(name: "Projects", path: "~", hidden: true, holdsProjects: true)
    let projectID = ProjectID()
    let personal: Pair, sibling: Pair
    /// Marked by `coordinatorFor` and living in the hidden Space.
    let coordinator: Pair
    /// Marked by `projectWorkerFor`, in the shared folder.
    let worker: Pair
    /// Carries no marker at all: only a receipt names it.
    let receiptWorker: Pair
    /// A run of the owned automation, found by its `automationOrigin`.
    let run: Pair
    let owned: Automation, ordinary: Automation
    let document: [String: Any]

    var activeAgents: Set<String> { [personal.agent.id.rawValue, sibling.agent.id.rawValue] }
    var frozenAgents: Set<String> { Set([coordinator, worker, receiptWorker, run].map { $0.agent.id.rawValue }) }
    var frozenTabs: Set<String> { Set([coordinator, worker, receiptWorker, run].map { $0.tab.id.rawValue }) }

    static func thread(in space: Space, name: String) -> Pair {
        let id = AgentID()
        let pane = LeafPane(cwd: space.path, agentID: id)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        return (Agent(id: id, name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id), tab)
    }

    static func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    init() throws {
        personal = Self.thread(in: shared, name: "Personal")
        sibling = Self.thread(in: shared, name: "Same folder")
        var coordinator = Self.thread(in: hidden, name: "Coordinator")
        coordinator.agent.coordinatorFor = projectID
        var worker = Self.thread(in: shared, name: "Worker")
        worker.agent.projectWorkerFor = projectID
        receiptWorker = Self.thread(in: shared, name: "Receipt worker")
        owned = Automation(name: "Project watch", prompt: "Check", cwd: shared.path, projectID: projectID)
        ordinary = Automation(name: "Ordinary watch", prompt: "Check", cwd: shared.path)
        var run = Self.thread(in: shared, name: "Run")
        run.agent.automationOrigin = AutomationOrigin(automationID: owned.id)
        self.coordinator = coordinator; self.worker = worker; self.run = run

        let threads = [personal, sibling, coordinator, worker, receiptWorker, run]
        var document = try Self.object(ShepherdState(spaces: [shared, hidden], tabs: threads.map(\.tab), agents: threads.map(\.agent),
                                                    automations: [owned, ordinary]))
        // Fields this build does not model must survive too.
        let kept = Set([coordinator, worker, receiptWorker, run].map { $0.agent.id.rawValue })
        document["agents"] = (document["agents"] as? [[String: Any]] ?? []).map { record in
            var record = record
            if kept.contains(record["id"] as? String ?? "") { record["futureAgentField"] = ["nested": [1, 2.5, "x"]] }
            return record
        }
        document["projects"] = [[
            "id": projectID.rawValue, "name": "Old", "coordinatorAgentID": coordinator.agent.id.rawValue, "revision": 7,
            "tasks": [["id": "t1", "workerAgentID": worker.agent.id.rawValue, "futureTaskField": true]],
            "futureProjectField": ["a": 1],
        ] as [String: Any]]
        document["projectExecutions"] = [[
            "key": ["projectID": projectID.rawValue, "operationID": UUID().uuidString],
            "assignment": ["reservedWorkerID": receiptWorker.agent.id.rawValue],
            "phase": "settled", "futureReceiptField": "keep",
        ] as [String: Any]]
        document["missions"] = [["id": "ancient"]]
        self.document = document
    }

    func write(to url: URL) throws {
        try JSONSerialization.data(withJSONObject: document).write(to: url)
    }

    /// The records that must never change: what `data` holds of the retired Project data, by collection and id.
    func frozenView(of data: Data) throws -> NSDictionary {
        guard let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        var view: [String: Any] = [:]
        let sets: [String: Set<String>] = ["agents": frozenAgents, "tabs": frozenTabs,
                                           "spaces": [hidden.id.rawValue], "automations": [owned.id.rawValue]]
        for (key, ids) in sets {
            let records = (saved[key] as? [[String: Any]] ?? []).filter { ids.contains($0["id"] as? String ?? "") }
            view[key] = Dictionary(uniqueKeysWithValues: records.map { ($0["id"] as? String ?? "", $0) })
        }
        for key in ["projects", "projectExecutions", "missions"] { view[key] = saved[key] }
        return view as NSDictionary
    }
}

/// Retired logical Projects: kept as saved, out of everything that runs.
@Suite("Legacy Project freeze")
struct LegacyProjectFreezeTests {
    private func scratch() throws -> (dir: URL, url: URL) {
        let dir = try makeTempDirectory()
        return (dir, dir.appendingPathComponent("state.json"))
    }

    @Test func splitFollowsMarkersAndReferencesNotNamesOrFolders() throws {
        let world = try LegacyWorkspace()
        let (freeze, active) = try #require(LegacyProjectFreeze.split(world.document))
        #expect(freeze.frozenAgentIDs == world.frozenAgents)
        #expect(freeze.frozenTabIDs == world.frozenTabs)
        #expect(freeze.frozenSpaceIDs == [world.hidden.id.rawValue])
        #expect(freeze.frozenAutomationIDs == [world.owned.id.rawValue])
        #expect(freeze.projectRecordCount == 1 && freeze.executionRecordCount == 1)
        func ids(_ key: String) -> Set<String> { Set((active[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }) }
        #expect(ids("agents") == world.activeAgents)
        #expect(ids("spaces") == [world.shared.id.rawValue])
        #expect(ids("automations") == [world.ordinary.id.rawValue])
        #expect(active["projects"] == nil && active["projectExecutions"] == nil)
    }

    @Test func aWorkspaceWithoutLegacyRecordsIsNotSplit() throws {
        var document = try LegacyWorkspace.object(ShepherdState())
        document["missions"] = [["id": "ancient"]]
        #expect(LegacyProjectFreeze.split(document) == nil)
    }

    @Test func theActiveStateHasNoProjectRecordsAndEveryWriteRestoresThem() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        try world.write(to: url)
        let original = try Data(contentsOf: url)

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError == nil && !store.didRecover)
        #expect(Set(store.state.agents.map(\.id.rawValue)) == world.activeAgents)
        #expect(store.state.spaces == [world.shared])
        #expect(store.state.automations == [world.ordinary])
        #expect(store.state.projects.isEmpty && store.state.projectExecutions.isEmpty)
        #expect(try Data(contentsOf: url) == original)

        try store.update { $0.agents[0].name = "Renamed" }
        try store.update { $0.spaces[0].name = "Renamed too" }
        let saved = try Data(contentsOf: url)
        #expect(try world.frozenView(of: saved) == world.frozenView(of: original))
        // Nothing opened or wrote Project history for an unrelated write.
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.allSatisfy { !$0.hasPrefix("project-history") && !$0.hasPrefix("logical-projects") })

        let reopened = StateStore(url: url, retiresLogicalProjects: true)
        #expect(reopened.state == store.state)
        #expect(reopened.state.agents.first?.name == "Renamed")
        // The saved file still holds every retired record as it was, not a filtered copy.
        #expect(try world.frozenView(of: Data(contentsOf: url)) == world.frozenView(of: original))
    }

    @Test func aStagedOffQueueSaveCarriesTheFrozenRecords() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        try world.write(to: url)
        let original = try Data(contentsOf: url)
        let store = StateStore(url: url, retiresLogicalProjects: true)
        var proposed = store.state
        proposed.agents[0].name = "Staged"

        let staged = try StateStore.stageUpdate(proposed, before: store.state, at: url, prepareHistory: false, freeze: store.legacyFreeze)
        defer { _ = unlink(staged.url.path) }
        #expect(staged.carriesLegacyFreeze)
        #expect(try world.frozenView(of: Data(contentsOf: staged.url)) == world.frozenView(of: original))
        try store.commitLogicalProjects(proposed, version: store.version, staged: staged)
        #expect(try world.frozenView(of: Data(contentsOf: url)) == world.frozenView(of: original))
        #expect(StateStore(url: url, retiresLogicalProjects: true).state == proposed)
    }

    @Test func aFileStagedWithoutTheFrozenRecordsIsRefused() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        try world.write(to: url)
        let original = try Data(contentsOf: url)
        let store = StateStore(url: url, retiresLogicalProjects: true)
        let bare = StateStore.LogicalProjectsStage(url: dir.appendingPathComponent(".logical-project-state-bare"), state: store.state)
        #expect(throws: (any Error).self) { try store.commitLogicalProjects(store.state, version: store.version, staged: bare) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func anActiveRecordCannotShadowAFrozenOne() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        try world.write(to: url)
        let original = try Data(contentsOf: url)
        let store = StateStore(url: url, retiresLogicalProjects: true)
        let before = store.state
        #expect(throws: (any Error).self) {
            try store.update { $0.automations.append(Automation(id: world.owned.id, name: "Clash", prompt: "x", cwd: "/tmp")) }
        }
        #expect(store.state == before)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func deletingASharedSpaceKeepsItsRecordForTheFrozenOnesAndDoesNotBringItBack() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        try world.write(to: url)
        let original = try Data(contentsOf: url)
        let store = StateStore(url: url, retiresLogicalProjects: true)

        try store.update { state in
            state.agents.removeAll()
            state.tabs.removeAll()
            state.spaces.removeAll { $0.id == world.shared.id }
        }
        #expect(store.state.spaces.isEmpty && store.state.agents.isEmpty)
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var spaces = try #require(saved["spaces"] as? [[String: Any]])
        let kept = try #require(spaces.first { $0["id"] as? String == world.shared.id.rawValue })
        #expect(kept[LegacyProjectFreeze.retentionKey] as? Bool == true && kept["path"] as? String == world.shared.path)
        #expect(try world.frozenView(of: Data(contentsOf: url)) == world.frozenView(of: original))
        // Every frozen agent and tab still has the Space and tab it names.
        let spaceIDs = Set(spaces.compactMap { $0["id"] as? String })
        let tabIDs = Set((saved["tabs"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        for agent in saved["agents"] as? [[String: Any]] ?? [] {
            #expect(spaceIDs.contains(agent["spaceID"] as? String ?? "") && tabIDs.contains(agent["tabID"] as? String ?? ""))
        }

        let reopened = StateStore(url: url, retiresLogicalProjects: true)
        #expect(reopened.state.spaces.isEmpty)
        #expect(reopened.legacyFreeze?.frozenSpaceIDs.contains(world.shared.id.rawValue) == true)
        let space = Space(name: "new", path: "/tmp/new")
        try reopened.update { $0.spaces.append(space) }
        saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        spaces = try #require(saved["spaces"] as? [[String: Any]])
        #expect(Set(spaces.compactMap { $0["id"] as? String }) == [world.hidden.id.rawValue, world.shared.id.rawValue, space.id.rawValue])
        #expect(StateStore(url: url, retiresLogicalProjects: true).state.spaces == [space])
    }

    @Test func recoveryRepairsOnlyTheActiveRemainderAndKeepsTheOriginalWhole() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try LegacyWorkspace()
        var document = world.document
        var agents = try #require(document["agents"] as? [[String: Any]])
        let index = try #require(agents.firstIndex { $0["id"] as? String == world.personal.agent.id.rawValue })
        agents[index]["name"] = 123
        document["agents"] = agents
        let damaged = try JSONSerialization.data(withJSONObject: document)
        try damaged.write(to: url)

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError == nil && store.didRecover)
        #expect(Set(store.state.agents.map(\.id.rawValue)) == [world.sibling.agent.id.rawValue])
        let copy = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("state.json.recovery-") })
        #expect(try Data(contentsOf: copy) == damaged)
        #expect(try Data(contentsOf: url) == damaged)

        try store.update { $0.agents[0].name = "After recovery" }
        #expect(try world.frozenView(of: Data(contentsOf: url)) == world.frozenView(of: damaged))
    }

    @Test func withRetirementOffAStoreStillLoadsAndSavesTheWholeFile() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateStore(url: url)
        #expect(!store.retiresLogicalProjects)
        #expect(store.legacyFreeze == nil)
        let space = Space(name: "web", path: "/tmp/web")
        try store.update { $0.spaces.append(space) }
        #expect(try JSONDecoder().decode(ShepherdState.self, from: Data(contentsOf: url)).spaces == [space])
    }

    @Test func unicodeEscapedRetentionKeyStillTriggersLegacyFreeze() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = Space(name: "active", path: "/tmp/active")
        let retired = Space(name: "retired", path: "/tmp/retired")
        let json = """
        {"spaces":[
          {"id":"\(kept.id.rawValue)","name":"active","path":"/tmp/active"},
          {"id":"\(retired.id.rawValue)","name":"retired","path":"/tmp/retired","retired\\u0050rojectRetention":true}
        ],"tabs":[],"agents":[],"automations":[],"designs":[],"projects":[],"projectExecutions":[]}
        """
        try Data(json.utf8).write(to: url)

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError == nil && !store.didRecover)
        #expect(store.state.spaces == [kept])
        #expect(store.legacyFreeze?.frozenSpaceIDs == [retired.id.rawValue])
    }

    @Test func projectsOnlyWorkspaceWithoutOtherMarkersStillTriggersLegacyFreeze() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let space = Space(name: "active", path: "/tmp/active")
        let projectID = ProjectID()
        let json = """
        {"spaces":[{"id":"\(space.id.rawValue)","name":"active","path":"/tmp/active"}],
         "tabs":[],"agents":[],"automations":[],"designs":[],
         "projects":[{"id":"\(projectID.rawValue)","name":"Old","revision":1,"tasks":[],"futureField":true}],
         "projectExecutions":[]}
        """
        try Data(json.utf8).write(to: url)

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError == nil && !store.didRecover)
        #expect(store.state.spaces == [space])
        #expect(store.state.projects.isEmpty)
        #expect(store.legacyFreeze?.projectRecordCount == 1)

        try store.update { $0.spaces[0].name = "renamed" }
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let projects = try #require(saved["projects"] as? [[String: Any]])
        #expect(projects.count == 1)
        #expect(projects[0]["id"] as? String == projectID.rawValue)
        #expect(projects[0]["futureField"] as? Bool == true)
    }

    @Test(arguments: [
        ("utf16-bom", String.Encoding.utf16),
        ("utf16-le", String.Encoding.utf16LittleEndian),
        ("utf16-be", String.Encoding.utf16BigEndian),
        ("utf32-le", String.Encoding.utf32LittleEndian),
        ("utf32-be", String.Encoding.utf32BigEndian),
    ])
    func nonUTF8EncodedStateWithOnlyRetentionKeyStillFreezesAcrossSaveAndReload(label: String, encoding: String.Encoding) throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = Space(name: "active", path: "/tmp/active")
        let retired = Space(name: "retired", path: "/tmp/retired")
        let json = """
        {"spaces":[
          {"id":"\(kept.id.rawValue)","name":"active","path":"/tmp/active"},
          {"id":"\(retired.id.rawValue)","name":"retired","path":"/tmp/retired","\(LegacyProjectFreeze.retentionKey)":true}
        ],"tabs":[],"agents":[],"automations":[],"designs":[],"projects":[],"projectExecutions":[]}
        """
        let data = try #require(json.data(using: encoding), "encode \(label)")
        try data.write(to: url)

        // Confirm PersistedFile itself supports this encoding before checking freeze behavior.
        guard case .loaded = PersistedFile<ShepherdState>.decode(data, validate: { try $0.validate() }) else {
            Issue.record("PersistedFile did not decode \(label)")
            return
        }

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError == nil && !store.didRecover, "\(label)")
        #expect(store.state.spaces == [kept], "\(label) must freeze retired space")
        #expect(store.legacyFreeze?.frozenSpaceIDs == [retired.id.rawValue], "\(label) must record frozen space ID")

        try store.update { $0.spaces[0].name = "renamed" }
        let reopened = StateStore(url: url, retiresLogicalProjects: true)
        #expect(reopened.recoveryError == nil && !reopened.didRecover, "\(label) reload")
        #expect(reopened.state.spaces.map(\.id) == [kept.id], "\(label) reload active space")
        #expect(reopened.state.spaces.first?.name == "renamed", "\(label) reload renamed space")
        #expect(reopened.legacyFreeze?.frozenSpaceIDs == [retired.id.rawValue], "\(label) reload frozen space ID")

        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let spaces = try #require(saved["spaces"] as? [[String: Any]])
        #expect(Set(spaces.compactMap { $0["id"] as? String }) == [kept.id.rawValue, retired.id.rawValue], "\(label) saved spaces")
        let savedRetired = try #require(spaces.first { $0["id"] as? String == retired.id.rawValue })
        #expect(savedRetired[LegacyProjectFreeze.retentionKey] as? Bool == true, "\(label) saved retention flag")
    }

    @Test func malformedDataWithNULBytesIsStillRejected() throws {
        let (dir, url) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let malformed = Data(#"{"spaces":[],"tabs":[],"agents":[]}"#.utf8) + Data([0x00, 0x7D])
        try malformed.write(to: url)

        let store = StateStore(url: url, retiresLogicalProjects: true)
        #expect(store.recoveryError != nil)
        #expect(throws: StateStoreError.self) {
            try store.update { $0.spaces.append(Space(name: "x", path: "/tmp/x")) }
        }
        #expect(try Data(contentsOf: url) == malformed)
    }
}
