import ShepherdCore
import ShepherdProtocol

/// Only positive evidence from the selected harness counts, never a provider name alone.
enum SpawnSpeed {
    /// A follow-up uses the thread as it is. Never reapply the original request, or transfer it
    /// to a different model. A person turning Fast off on the worker is always respected.
    static func allowsDelivery(to agent: Agent, requested: ServiceTier?, model: String?) -> Bool {
        guard agent.serviceTier == .fast, let requested else { return true }
        guard requested == .fast, let actual = agent.model else { return false }
        return (agent.engine ?? .pi).qualified(actual) == model
    }

    static func supportsFast(engine: AgentEngine, model: String, listing: ModelListing) -> Bool {
        guard listing.models.contains(model),
              listing.serviceTiers?[model]?.contains(ServiceTier.fast.rawValue) == true else { return false }
        switch engine {
        case .kestrel:
            guard let resolved = try? KestrelLaunch.model(model) else { return false }
            return KestrelLaunch.speedProviders.contains(resolved.provider)
                && ServiceTierSupport.tiers(for: .init(provider: resolved.label, id: resolved.id)).contains(.fast)
        case .codex:
            return model.hasPrefix("openai/") && model.count > "openai/".count
        default:
            return false
        }
    }
}

extension SessionServer {
    /// After resolving the exact qualified model and before creating anything. The return value belongs
    /// to this request only. Never accept a claim of approval from a tool, a prompt or a parent turn.
    @MainActor
    func authorizeSpawnSpeed(_ speed: ServiceTier?, model: String?, sender: AgentID, cwd: String, prompt: String,
                             defaults: @MainActor () -> ThreadHosting.Defaults) async throws -> ServiceTier? {
        guard speed == .fast else { return speed }
        let model = try await validateFastSpawn(model: model)
        try await confirmFastSpawn(model: model, sender: sender, cwd: cwd, prompt: prompt, defaults: defaults)
        return .fast
    }

    /// Batch callers check every capability before asking the person about any one assignment.
    @MainActor
    @discardableResult
    func validateFastSpawn(model: String?) async throws -> String {
        let unsupported = AgentStartFailure(message: "Fast requires a listed Kestrel OpenAI or Codex model offering Fast. Do not retry.")
        guard let model else { throw unsupported }
        let picked = AgentEngine.parse(model)
        guard picked.engine == .kestrel || picked.engine == .codex,
              enabledHarnesses.contains(picked.engine), let harness = harnesses[picked.engine] else { throw unsupported }
        // Picker caches can include a previous listing after discovery failed.
        guard let listing = try? await Task.detached(operation: { try harness.models() }).value,
              SpawnSpeed.supportsFast(engine: picked.engine, model: picked.model, listing: listing) else { throw unsupported }
        return model
    }

    @MainActor
    func confirmFastSpawn(model: String, sender: AgentID, cwd: String, prompt: String,
                          defaults: @MainActor () -> ThreadHosting.Defaults) async throws {
        if defaults().serviceTier != .fast {
            let approved = await withCheckedContinuation { continuation in
                relayToApp(.confirmFastSpawn(sender: sender, model: model, cwd: cwd, prompt: prompt)) { result in
                    continuation.resume(returning: result == .done(text: "approve_fast"))
                }
            }
            guard approved, !Task.isCancelled, state.agents.contains(where: { $0.id == sender }) else {
                throw AgentStartFailure(message: "Fast was not approved in Shepherd on this Mac. Do not retry.")
            }
        }
    }
}
