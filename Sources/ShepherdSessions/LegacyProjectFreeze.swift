import Foundation
import ShepherdCore

/// The legacy logical-Project records of a saved workspace, held out of the active state as the raw
/// JSON they were saved in, fields this build does not model included.
///
/// The workspace splits at load, before recovery, startup cleanup or any Project service looks at it:
/// the active state (what the server, its clients and every service see) has no Project, receipt,
/// coordinator, worker, owned automation or hidden Project Space. Every save then goes through
/// `merged(_:)`, which writes the active records and restores the frozen JSON values, so no ordinary
/// write, undo, rename or recovery can alter or drop them, and none of them is ever decoded, validated,
/// pruned or settled again. Membership follows ownership markers and recorded task and receipt
/// references, never names or paths, so ordinary threads that share a Project's folder stay active.
///
/// A shared Space a frozen record names stays reachable when the person deletes it from the active
/// workspace: its last raw record is written back carrying `retentionKey`, which the next load reads as
/// frozen too, so the frozen records never point at a Space the file no longer has.
struct LegacyProjectFreeze: @unchecked Sendable {
    /// Marks a deleted shared Space kept only for frozen records. An older build ignores the key.
    static let retentionKey = "retiredProjectRetention"

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    private static let splitKeys = ["spaces", "tabs", "agents", "automations"]
    private static let modelledKeys: Set<String> = ["spaces", "tabs", "agents", "automations", "designs",
                                                    "projects", "projectSummaries", "projectExecutions"]
    private static let immediateMarkerBytes: [Data] = [
        Data(#""holdsProjects""#.utf8),
        Data(#""retiredProjectRetention""#.utf8),
        Data(#""coordinatorFor""#.utf8),
        Data(#""projectWorkerFor""#.utf8),
        Data(#""executionFor""#.utf8),
        Data(#""projectID""#.utf8),
    ]
    private static let unicodeEscapeBytes = Data(#"\u"#.utf8)

    /// Fast raw-byte check for legacy markers that never appear in a clean modern workspace.
    /// `"projects"` and `"projectExecutions"` are omitted because modern files still encode empty
    /// arrays (`[]`); `needsSplit(_:rawData:)` checks whether those decoded arrays are non-empty.
    static func hasImmediateMarkers(in data: Data) -> Bool {
        immediateMarkerBytes.contains { data.range(of: $0) != nil }
    }

    /// Whether a successfully decoded `ShepherdState` still needs `split(_:)`: either it carries
    /// legacy records, or raw bytes cannot be trusted by the UTF-8 marker fast path (`\u` escapes
    /// could disguise an unmodelled marker key such as `retiredProjectRetention`, and any NUL byte
    /// indicates a non-UTF-8 encoding such as UTF-16/UTF-32).
    static func needsSplit(_ state: ShepherdState, rawData: Data) -> Bool {
        !state.projects.isEmpty
            || !state.projectExecutions.isEmpty
            || state.spaces.contains(where: \.holdsProjects)
            || state.automations.contains(where: { $0.projectID != nil })
            || state.agents.contains(where: { $0.coordinatorFor != nil || $0.projectWorkerFor != nil || $0.executionFor != nil })
            || rawData.range(of: unicodeEscapeBytes) != nil
            || containsNUL(rawData)
    }

    private static func containsNUL(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return false }
            return memchr(base, 0, buffer.count) != nil
        }
    }

    /// Top-level fields the active model does not know (and the ones it ignores), kept as they were.
    private let other: [String: Any]
    /// Frozen records by collection, in their saved order.
    private let records: [String: [Any]]
    private let projects: [Any]?
    private let projectExecutions: [Any]?
    /// Shared Spaces that frozen records name, as saved, by id.
    private let retained: [String: Any]
    private let ids: [String: Set<String>]

    var frozenAgentIDs: Set<String> { ids["agents"] ?? [] }
    var frozenTabIDs: Set<String> { ids["tabs"] ?? [] }
    var frozenSpaceIDs: Set<String> { ids["spaces"] ?? [] }
    var frozenAutomationIDs: Set<String> { ids["automations"] ?? [] }
    /// The design reference copies the frozen agents' grants name, by agent id.
    var frozenDesignPayloads: [String: Set<UUID>] {
        var found: [String: Set<UUID>] = [:]
        for case let agent as [String: Any] in records["agents"] ?? [] {
            guard let id = agent["id"] as? String else { continue }
            var payloads = Set<UUID>()
            for case let grant as [String: Any] in agent["designGrants"] as? [Any] ?? [] {
                if let text = grant["payload"] as? String, let payload = UUID(uuidString: text) { payloads.insert(payload) }
            }
            found[id] = payloads
        }
        return found
    }
    var projectRecordCount: Int { projects?.count ?? 0 }
    var executionRecordCount: Int { projectExecutions?.count ?? 0 }

    // MARK: Split

    /// The frozen records of `document` (a state.json object) and the document without them, or nil when
    /// it holds no legacy record, in which case nothing changes about how it is loaded and saved.
    static func split(_ document: [String: Any]) -> (freeze: LegacyProjectFreeze, active: [String: Any])? {
        func list(_ key: String) -> [Any] { document[key] as? [Any] ?? [] }
        func present(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }
        func flag(_ value: Any?) -> Bool { (value as? Bool) == true }
        let projects = list("projects"), executions = list("projectExecutions")

        var spaces = Set<String>(), agents = Set<String>(), tabs = Set<String>(), automations = Set<String>()
        for case let space as [String: Any] in list("spaces") where flag(space["holdsProjects"]) || flag(space[retentionKey]) {
            if let id = space["id"] as? String { spaces.insert(id) }
        }
        // Task workers, coordinators and execution workers are named by the Project records themselves.
        for case let project as [String: Any] in projects {
            if let coordinator = project["coordinatorAgentID"] as? String { agents.insert(coordinator) }
            for case let task as [String: Any] in project["tasks"] as? [Any] ?? [] {
                if let worker = task["workerAgentID"] as? String { agents.insert(worker) }
            }
        }
        for case let receipt as [String: Any] in executions {
            if let worker = (receipt["assignment"] as? [String: Any])?["reservedWorkerID"] as? String { agents.insert(worker) }
        }

        // Layouts name the agents they hold in leaf `agentID`s.
        var leafAgents: [String: Set<String>] = [:]
        for case let tab as [String: Any] in list("tabs") {
            guard let id = tab["id"] as? String else { continue }
            var found = Set<String>()
            collect(key: "agentID", in: tab["layout"] as Any, into: &found)
            leafAgents[id] = found
        }
        var agentsByTab: [String: [String]] = [:]
        for case let agent as [String: Any] in list("agents") {
            if let id = agent["id"] as? String, let tab = agent["tabID"] as? String { agentsByTab[tab, default: []].append(id) }
        }

        // Everything one frozen record drags along: its tab, the terminals beside it, the runs of its
        // automations, its side chats. Repeat until nothing more joins.
        var changed = true
        while changed {
            changed = false
            func join(_ set: inout Set<String>, _ id: String?) {
                if let id, set.insert(id).inserted { changed = true }
            }
            for case let automation as [String: Any] in list("automations") {
                guard let id = automation["id"] as? String else { continue }
                if present(automation["projectID"]) || (automation["agentID"] as? String).map(agents.contains) == true {
                    join(&automations, id)
                }
            }
            for case let agent as [String: Any] in list("agents") {
                guard let id = agent["id"] as? String else { continue }
                let owned = present(agent["coordinatorFor"]) || present(agent["projectWorkerFor"]) || present(agent["executionFor"])
                let run = ((agent["automationOrigin"] as? [String: Any])?["automationID"] as? String).map(automations.contains) == true
                let placed = (agent["spaceID"] as? String).map(spaces.contains) == true
                    || (agent["tabID"] as? String).map(tabs.contains) == true
                let side = (agent["sideChatOf"] as? String).map(agents.contains) == true
                let watcher = list("automations").contains { raw in
                    guard let automation = raw as? [String: Any], automation["agentID"] as? String == id,
                          let automationID = automation["id"] as? String else { return false }
                    return automations.contains(automationID)
                }
                if owned || run || placed || side || watcher { join(&agents, id) }
            }
            for case let tab as [String: Any] in list("tabs") {
                guard let id = tab["id"] as? String else { continue }
                let placed = (tab["spaceID"] as? String).map(spaces.contains) == true
                let inspected = (tab["inspectorFor"] as? String).map(agents.contains) == true
                let holds = !(leafAgents[id] ?? []).isDisjoint(with: agents) || (agentsByTab[id] ?? []).contains(where: agents.contains)
                if placed || inspected || holds { join(&tabs, id) }
            }
        }
        guard !(spaces.isEmpty && agents.isEmpty && tabs.isEmpty && automations.isEmpty && projects.isEmpty && executions.isEmpty) else {
            return nil
        }

        let frozenIDs = ["spaces": spaces, "tabs": tabs, "agents": agents, "automations": automations]
        var frozen: [String: [Any]] = [:]
        var active = document
        for key in splitKeys {
            guard let all = document[key] as? [Any] else { continue }
            let set = frozenIDs[key] ?? []
            func isFrozen(_ record: Any) -> Bool { ((record as? [String: Any])?["id"] as? String).map(set.contains) == true }
            frozen[key] = all.filter(isFrozen)
            active[key] = all.filter { !isFrozen($0) }
        }
        for key in ["projects", "projectExecutions", "projectSummaries"] { active[key] = nil }

        // Shared Spaces the frozen records name: the copy to keep if the person deletes one.
        var shared: [String: Any] = [:]
        for case let space as [String: Any] in active["spaces"] as? [Any] ?? [] {
            if let id = space["id"] as? String { shared[id] = space }
        }
        var retained: [String: Any] = [:]
        if !shared.isEmpty {
            var mentioned = Set<String>()
            let wanted = Set(shared.keys)
            for group in [frozen["agents"] ?? [], frozen["tabs"] ?? [], frozen["automations"] ?? [], projects, executions] {
                for record in group { collectStrings(in: record, matching: wanted, into: &mentioned) }
            }
            for id in mentioned { retained[id] = shared[id] }
        }

        var other: [String: Any] = [:]
        for (key, value) in document where !modelledKeys.contains(key) { other[key] = value }
        let freeze = LegacyProjectFreeze(other: other, records: frozen,
                                         projects: document["projects"] as? [Any],
                                         projectExecutions: document["projectExecutions"] as? [Any],
                                         retained: retained, ids: frozenIDs)
        return (freeze, active)
    }

    // MARK: Merge

    /// state.json for `state`, the active workspace: its own records, then the frozen ones exactly as
    /// they were saved. Throws, so nothing is written, when an active record would collide with one.
    func merged(_ state: ShepherdState) throws -> Data {
        guard var document = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state.persisted)) as? [String: Any] else {
            throw Failure("The workspace did not encode as an object.")
        }
        for (key, value) in other where document[key] == nil { document[key] = value }
        func identifiers(_ list: [Any]) -> Set<String> {
            Set(list.compactMap { ($0 as? [String: Any])?["id"] as? String })
        }
        for key in Self.splitKeys {
            let current = document[key] as? [Any] ?? []
            let frozen = records[key] ?? []
            guard identifiers(current).isDisjoint(with: ids[key] ?? []) else {
                throw Failure("A workspace \(key) record reuses a retired Project record's id; the write was refused so the retired record is kept.")
            }
            var next = current + frozen
            if key == "spaces" {
                let present = identifiers(next)
                for (id, raw) in retained.sorted(by: { $0.key < $1.key }) where !present.contains(id) {
                    var kept = raw as? [String: Any] ?? [:]
                    kept[Self.retentionKey] = true
                    next.append(kept)
                }
            }
            document[key] = next
        }
        if let projects { document["projects"] = projects }
        if let projectExecutions { document["projectExecutions"] = projectExecutions }
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: Scanning

    private static func collect(key: String, in value: Any, into found: inout Set<String>) {
        if let object = value as? [String: Any] {
            for (name, child) in object {
                if name == key, let id = child as? String { found.insert(id) } else { collect(key: key, in: child, into: &found) }
            }
        } else if let list = value as? [Any] {
            for child in list { collect(key: key, in: child, into: &found) }
        }
    }

    private static func collectStrings(in value: Any, matching wanted: Set<String>, into found: inout Set<String>) {
        if let text = value as? String {
            if wanted.contains(text) { found.insert(text) }
        } else if let object = value as? [String: Any] {
            for child in object.values { collectStrings(in: child, matching: wanted, into: &found) }
        } else if let list = value as? [Any] {
            for child in list { collectStrings(in: child, matching: wanted, into: &found) }
        }
    }

    private init(other: [String: Any], records: [String: [Any]], projects: [Any]?, projectExecutions: [Any]?,
                 retained: [String: Any], ids: [String: Set<String>]) {
        self.other = other; self.records = records; self.projects = projects
        self.projectExecutions = projectExecutions; self.retained = retained; self.ids = ids
    }
}
