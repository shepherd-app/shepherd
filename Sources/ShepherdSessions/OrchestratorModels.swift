import Foundation
import ShepherdCore

extension SessionServer {
    /// Use the same scoped discovery as admission. Never consult the picker cache or launch a worker.
    @MainActor
    func orchestratorModels(from id: AgentID, harness: String?, offset: Int) async throws -> String {
        func workerConfig() throws -> NewAgentConfig {
            guard let lead = state.agents.first(where: { $0.id == id }), lead.orchestrator?.stopped == false,
                  lead.sideChatOf == nil, lead.coordinatorFor == nil, lead.projectWorkerFor == nil,
                  lead.executionFor == nil, lead.designID == nil, lead.automationOrigin == nil,
                  onRemoteCreateAgent != nil else {
                throw OrchestratorRefusal("Only an active Orchestrator that can start local workers can list models.")
            }
            return NewAgentConfig(spaceID: lead.spaceID, workingDirectory: "", thinking: nil)
        }

        let config = try workerConfig()
        guard offset >= 0 else { throw OrchestratorRefusal("Use a nonnegative model offset.") }
        let engine = harness.map { AgentEngine(rawValue: $0) }
        let snapshot = try await launchSnapshot(for: config, engine: engine, provider: nil)
        _ = try workerConfig()
        return try OrchestratorModels.page(snapshot.inventory, offset: offset)
    }
}

enum OrchestratorModels {
    /// One JSON object per line keeps harness-supplied names separate from copyable IDs.
    static func page(_ inventory: LaunchInventory, offset: Int) throws -> String {
        let choices = inventory.choices.sorted {
            $0.engine == $1.engine ? $0.model < $1.model : $0.engine.rawValue < $1.engine.rawValue
        }
        let notices = inventory.problems.compactMap { engine, problem -> String? in
            switch problem {
            case .disabled, .incompatible, .notInstalled: return nil
            case .noModels: return "\(engine.rawValue) returned no models."
            default: return "\(engine.rawValue) listing unavailable. Check again before dispatch."
            }
        }.sorted()
        let count = choices.count + notices.count
        guard offset >= 0, offset <= count else {
            throw OrchestratorRefusal("Model offset out of range. Start again at offset 0.")
        }
        guard count > 0 else { return "No local worker listing available. Check the harness ID or omit the filter." }
        guard offset < count else { return "No more local worker models." }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var text = "Local worker models. Copy model exactly. Omit thinking when unknown.\n"
        var next = offset
        while next < count, next - offset < 50 {
            var line: String
            if next < choices.count {
                let choice = choices[next]
                let thinking = choice.levels?.map(\.rawValue).joined(separator: ", ") ?? "unknown"
                var row = ["model": choice.qualified, "thinking": thinking]
                // A long display label must never crowd out a usable model ID.
                if let name = choice.name, name.utf8.count <= 256 { row["name"] = name }
                line = String(decoding: try encoder.encode(row), as: UTF8.self)
            } else {
                line = notices[next - choices.count]
            }
            if line.utf8.count > 16_000 { line = "Oversized model row omitted. Do not infer its ID." }
            guard text.utf8.count + line.utf8.count < 16_384 else { break }
            text += line + "\n"
            next += 1
        }
        if next < count { text += "Call orchestrator_models with the same filter and offset \(next) for more." }
        return text
    }
}
