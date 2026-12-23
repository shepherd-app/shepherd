import Foundation
import ShepherdCore
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

struct TurnStoreTests {
    private static let agent = AgentID(rawValue: "00000000-0000-4000-8000-000000000001")
    private static let otherAgent = AgentID(rawValue: "00000000-0000-4000-8000-000000000003")
    private static let legacy = """
        {"00000000-0000-4000-8000-000000000001":[{"cwd":"/tmp/acme","startTree":"start","endTree":"end",
        "turn":{"id":"00000000-0000-4000-8000-000000000002","startedAt":1000,"state":"ready",
        "fileCount":1,"added":1,"removed":0,"files":[],"canUndo":false,"canRedo":false},
        "recovery":{"redo":false,"completed":[],"inFlight":"README.md"}}]}
        """

    @Test(arguments: ["truncated", "empty", "wrong-type", "bad-element", "unreadable"])
    func damageRefusesWritesAndRepairRestoresHistory(kind: String) throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let good = Data(Self.legacy.utf8)
        let damaged: Data = switch kind {
        case "truncated": Data(good.dropLast())
        case "empty": Data()
        case "wrong-type": Data("[]".utf8)
        case "bad-element": Data((Self.legacy.dropLast(2) + ",{}]}").utf8)
        default: good
        }
        try damaged.write(to: url)
        let unreadable = kind == "unreadable"
        if unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            #expect(throws: (any Error).self) { try Data(contentsOf: url) }
        }
        let store = TurnStore(url: url)
        #expect(store.all(Self.agent).isEmpty)
        store.remove(Self.agent)
        store.prune(keeping: [Self.agent])
        store.update(Self.agent) { _ in Issue.record("A damaged store ran an asynchronous mutation") }
        store.flush()
        #expect(throws: (any Error).self) {
            try store.updateAndCheckpoint(Self.agent) { _ in Issue.record("A damaged store staged a checkpoint") }
        }
        if unreadable {
            #expect(throws: (any Error).self) { try Data(contentsOf: url) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        #expect(try Data(contentsOf: url) == damaged)

        if !unreadable { try good.write(to: url, options: .atomic) }
        #expect(try store.history(Self.agent).records.last?.recovery?.inFlight == "README.md")
        try #require(store.published(Self.agent).last?.canUndo == true)
        try store.updateAndCheckpoint(Self.agent) { $0[0].recovery = nil }
        #expect(TurnStore(url: url).latest(Self.agent)?.turn.state == .ready)
    }

    @Test func envelopeLoadsAndCheckpointsWriteTheLegacyShape() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data("{\"version\":1,\"value\":\(Self.legacy)}".utf8).write(to: url)
        let store = TurnStore(url: url)
        let records = store.all(Self.agent)
        try #require(records.last?.recovery?.inFlight == "README.md")
        try store.updateAndCheckpoint(Self.agent) { _ in }
        let persisted = try JSONDecoder().decode([String: [TurnRecord]].self, from: Data(contentsOf: url))
        #expect(persisted == [Self.agent.rawValue: records])
    }

    /// Delayed saves, held until the test runs them.
    private static func holdWrites(of store: TurnStore) -> Locked<[(DispatchQueue, @Sendable () -> Void)]> {
        let held = Locked<[(DispatchQueue, @Sendable () -> Void)]>([])
        store.later = { queue, _, work in held.withValue { $0.append((queue, work)) } }
        return held
    }

    private static func saved(_ url: URL) throws -> [String: [TurnRecord]] {
        try JSONDecoder().decode([String: [TurnRecord]].self, from: Data(contentsOf: url))
    }

    @Test func updatesWithinTheDelayMakeOneWrite() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        let held = Self.holdWrites(of: store)
        let writes = Locked(0)
        store.beforeWrite = { _ in writes.withValue { $0 += 1 } }
        for prompt in ["one", "two", "three"] { store.update(Self.agent) { $0[0].turn.prompt = prompt } }
        #expect(held.current.count == 1 && writes.current == 0)
        for (queue, work) in held.current { queue.sync(execute: work) }
        #expect(writes.current == 1)
        #expect(try Self.saved(url)[Self.agent.rawValue]?.first?.turn.prompt == "three")
    }

    @Test(arguments: [false, true])
    func anEarlierSaveLeavesTheDelayedOneNothingToWrite(checkpoint: Bool) throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        let held = Self.holdWrites(of: store)
        let writes = Locked(0)
        store.beforeWrite = { _ in writes.withValue { $0 += 1 } }
        store.update(Self.agent) { $0[0].turn.prompt = "pending" }
        if checkpoint {
            try store.updateAndCheckpoint(Self.otherAgent) { $0 = [TurnRecord(turn: .init(startedAt: 1, state: .ready), cwd: root.path)] }
        } else {
            store.flush()
        }
        #expect(writes.current == 1)
        #expect(try Self.saved(url)[Self.agent.rawValue]?.first?.turn.prompt == "pending")
        for (queue, work) in held.current { queue.sync(execute: work) }
        store.flush()
        #expect(writes.current == 1)
    }

    @Test func aWriteEncodesOnlyTheAgentsThatChanged() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let store = TurnStore(url: url)
        _ = Self.holdWrites(of: store)
        let agents = (0..<50).map { _ in AgentID() }
        for (index, agent) in agents.enumerated() {
            store.update(agent) { $0 = [TurnRecord(turn: .init(prompt: "a \"quoted\" / line", startedAt: Double(index), state: .ready), cwd: root.path)] }
        }
        store.flush()
        let encoded = Locked<[String]>([])
        store.onEncode = { key in encoded.withValue { $0.append(key) } }
        store.update(agents[7]) { $0[0].turn.prompt = "changed" }
        store.flush()
        #expect(encoded.current == [agents[7].rawValue])
        var expected = Dictionary(uniqueKeysWithValues: agents.map { ($0.rawValue, store.all($0)) })
        #expect(try Self.saved(url) == expected)

        store.remove(agents[3])
        store.flush()
        expected[agents[3].rawValue] = nil
        #expect(try Self.saved(url) == expected)
        #expect(encoded.current.count == 1)
    }

    @Test func queuedSaveRechecksDiskBeforeReplacingIt() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let good = Data(Self.legacy.utf8)
        let damaged = Data(good.dropLast())
        try good.write(to: url)
        let store = TurnStore(url: url)
        // Damage lands after staging but before the atomic replacement.
        store.beforeWrite = { _ in try damaged.write(to: url, options: .atomic) }
        store.update(Self.agent) { $0[0].turn.prompt = "unflushed prompt" }
        store.flush()
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test func turnUpdatesStageWithoutCheckingDisk() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        try #require(store.latest(Self.agent) != nil)
        let damaged = Data("{".utf8)
        try damaged.write(to: url, options: .atomic)
        #expect(store.update(Self.agent) { _ in true } == true, "only write and history recheck the warm file")
        store.flush()
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test func anUnchangedFileIsNotDecodedAgain() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let good = Data(Self.legacy.utf8)
        try good.write(to: url)
        let store = TurnStore(url: url)
        let loads = Locked(0)
        store.beforeLoad = { loads.withValue { $0 += 1 } }
        _ = try store.history(Self.agent)
        _ = try store.history(Self.agent)
        #expect(loads.current == 1)
        try store.updateAndCheckpoint(Self.agent) { $0[0].turn.prompt = "checkpoint" }
        _ = try store.history(Self.agent)
        #expect(loads.current == 1, "the store's own write is not read back")
        try good.write(to: url, options: .atomic)
        _ = try store.history(Self.agent)
        #expect(loads.current == 2)
    }

    @Test func anUpdateThatChangesNothingWritesOnlyToRetryAFailedSave() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        let writes = Locked(0)
        store.beforeWrite = { _ in
            if writes.withValue({ $0 += 1; return $0 }) == 1 { throw CocoaError(.fileWriteNoPermission) }
        }
        store.update(Self.agent) { _ in }
        store.flush()
        #expect(writes.current == 0)
        store.update(Self.agent) { $0[0].turn.prompt = "kept" }
        store.flush()
        store.update(Self.agent) { _ in }
        store.flush()
        #expect(writes.current == 2)
        #expect(TurnStore(url: url).latest(Self.agent)?.turn.prompt == "kept")
        store.update(Self.agent) { _ in }
        store.flush()
        #expect(writes.current == 2)
    }

    @Test func aStoppingHostLetsNoLaterSaveWait() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        let delays = Locked<[TimeInterval]>([])
        store.later = { _, delay, _ in delays.withValue { $0.append(delay) } }
        store.update(Self.agent) { $0[0].turn.prompt = "waiting" }
        store.writeThrough()
        #expect(try Self.saved(url)[Self.agent.rawValue]?.first?.turn.prompt == "waiting")
        store.update(Self.agent) { $0[0].turn.prompt = "settled during the stop" }
        store.flush()
        store.delayWrites()
        store.update(Self.agent) { $0[0].turn.prompt = "not replaced after all" }
        #expect(delays.current == [store.writeDelay, 0, store.writeDelay])
    }

    @Test func damageFoundWhileAWriteWaitsKeepsTheFile() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        _ = Self.holdWrites(of: store)
        store.update(Self.agent) { $0[0].turn.prompt = "waiting" }
        let damaged = Data("{".utf8)
        try damaged.write(to: url, options: .atomic)
        #expect(throws: (any Error).self) { try store.history(Self.agent) }
        store.flush()
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test func repairKeepsUnflushedTurnsRunningInTheLiveHost() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let good = Data(Self.legacy.replacingOccurrences(of: "\"ready\"", with: "\"running\"").utf8)
        let store = TurnStore(url: url)
        let live = TurnRecord(turn: .init(startedAt: 2000, state: .running), cwd: root.path)
        let damaged = Data("{".utf8)
        store.beforeWrite = { _ in
            if (try? Data(contentsOf: url)) != good { try damaged.write(to: url, options: .atomic) }
        }
        store.update(Self.agent) { $0 = [live] }
        store.flush()
        try #require(throws: (any Error).self) { try store.history(Self.agent) }
        try good.write(to: url, options: .atomic)
        #expect(try store.history(Self.agent).records.last == live)
        store.flush()
        let persisted = try JSONDecoder().decode([String: [TurnRecord]].self, from: Data(contentsOf: url))
        #expect(persisted[Self.agent.rawValue]?.last == live)
        #expect(TurnStore(url: url).latest(Self.agent)?.turn.state == .unavailable, "only cold startup relabels running turns")
    }

    @Test func repairAfterDamagedStartupMarksRunningTurnsUnavailableAndPrunesDeletedAgents() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data("{".utf8).write(to: url)
        let store = TurnStore(url: url)
        store.prune(keeping: [Self.agent])
        let interrupted = TurnRecord(turn: .init(startedAt: 1000, state: .running), cwd: root.path, startTree: "start")
        let deleted = TurnRecord(turn: .init(startedAt: 2000, state: .ready), cwd: root.path)
        try JSONEncoder().encode([Self.agent.rawValue: [interrupted], Self.otherAgent.rawValue: [deleted]])
            .write(to: url, options: .atomic)

        let repaired = try #require(store.history(Self.agent).records.last)
        #expect(repaired.turn.id == interrupted.turn.id)
        #expect(repaired.turn.state == .unavailable)
        #expect(store.all(Self.otherAgent).isEmpty)
        store.flush()
        let persisted = try JSONDecoder().decode([String: [TurnRecord]].self, from: Data(contentsOf: url))
        #expect(persisted == [Self.agent.rawValue: [repaired]])
    }

    @Test func repairInLiveHostOnlyKeepsHostOwnedTurnsRunning() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        let store = TurnStore(url: url)
        let live = TurnRecord(turn: .init(startedAt: 2000, state: .running), cwd: root.path)
        let interrupted = TurnRecord(turn: .init(startedAt: 1000, state: .running), cwd: root.path, startTree: "start")
        try store.updateAndCheckpoint(Self.agent) { $0 = [live] }
        try Data("{".utf8).write(to: url, options: .atomic)
        try #require(throws: (any Error).self) { try store.history(Self.agent) }
        try JSONEncoder().encode([Self.otherAgent.rawValue: [interrupted]]).write(to: url, options: .atomic)

        let repaired = try #require(store.history(Self.otherAgent).records.last)
        #expect(repaired.turn.id == interrupted.turn.id)
        #expect(repaired.turn.state == .unavailable)
        #expect(store.latest(Self.agent) == live)
        store.flush()
        let persisted = try JSONDecoder().decode([String: [TurnRecord]].self, from: Data(contentsOf: url))
        #expect(persisted == [Self.agent.rawValue: [live], Self.otherAgent.rawValue: [repaired]])
    }

    @Test func deletionRepairsDamageAndDropsPastHistory() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("turns.json")
        try Data(Self.legacy.utf8).write(to: url)
        let store = TurnStore(url: url)
        try #require(store.latest(Self.agent) != nil)
        try Data("{".utf8).write(to: url, options: .atomic)
        try #require(throws: (any Error).self) { try store.history(Self.agent) }
        try FileManager.default.removeItem(at: url)
        #expect(try store.history(Self.agent).records.isEmpty)
        #expect(store.published(Self.agent).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
