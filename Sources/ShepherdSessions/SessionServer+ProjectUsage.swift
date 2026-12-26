import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// What `project`'s coordinator, its tasks' threads (archived ones too) and their helpers have spent, from their session files on
    /// this owner (`ProjectUsageReader`). The state is read on the server queue; the files are read off it.
    func projectUsage(_ project: Project) async throws -> ProjectUsage {
        // Resolved tasks the working set no longer holds still spent what they spent. A history store that cannot be read only
        // leaves them out.
        let archived = (try? await projectHistoryRead { try $0.archivedTasks(project) }) ?? []
        struct Plan: Sendable {
            var usage: ProjectUsage.Thread
            var sessionID: String
        }
        let plans = try await enqueue { () throws -> [Plan] in
            let p = try self.runtimeProject(project.id)
            let agents = self.store.state.agents
            func session(_ agent: AgentID, _ known: String?) -> String {
                known ?? agents.first(where: { $0.id == agent })?.effectivePiSessionID ?? agent.rawValue
            }
            var plans: [Plan] = []
            if let coordinator = p.coordinatorAgentID {
                plans.append(Plan(usage: .init(id: coordinator, role: .coordinator, title: "Coordinator"), sessionID: session(coordinator, nil)))
            }
            let hot = Set(p.tasks.map(\.id))
            for (task, isArchived) in p.tasks.map({ ($0, false) }) + archived.filter({ !hot.contains($0.id) }).map({ ($0, true) })
            where !plans.contains(where: { $0.usage.id == task.workerAgentID }) {
                plans.append(Plan(usage: .init(id: task.workerAgentID, role: .task, taskID: task.id, title: task.title, phase: task.phase,
                                               archived: isArchived, unavailable: task.destination != .local),
                                  sessionID: session(task.workerAgentID, task.workerSessionID)))
            }
            return plans
        }
        let sessionsRoot = pi.sessionsRoot
        let helpersRoot = URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("children", isDirectory: true)
        let cache = projectUsageCache
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let files = cache.sessionFiles(ids: Set(plans.filter { !$0.usage.unavailable }.map(\.sessionID)), in: sessionsRoot)
                let sessions = cache.parsedFiles(plans.map { (files[$0.sessionID] ?? []).map { ($0, .pi) } }).map { $0.compactMap { $0 } }
                let helpers = sessions.map { parsed in
                    var seen = Set<String>()
                    return parsed.flatMap(\.helpers).filter { seen.insert($0.id).inserted }
                }
                let helperFiles = cache.parsedFiles(helpers.map { $0.map {
                    (helpersRoot.appendingPathComponent($0.id, isDirectory: true).appendingPathComponent("session.jsonl"), .pi)
                } })
                let threads = plans.indices.map { index -> ProjectUsageReader.Thread in
                    .init(usage: plans[index].usage, sessions: [], sessionRecords: sessions[index].map(\.records),
                          helpers: zip(helpers[index], helperFiles[index]).map { .init(id: $0.id, name: $0.name, records: $1?.records) })
                }
                continuation.resume(returning: ProjectUsageReader.usage(threads, now: Date()))
            }
        }
    }
}
