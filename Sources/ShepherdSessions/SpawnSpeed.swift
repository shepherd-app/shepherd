import ShepherdCore
import ShepherdProtocol

/// Only positive evidence from the selected harness counts, never a provider name alone. And only a route bound to the
/// signed-in account counts: Codex reads its listing behind `account/read` and its launch refuses a Fast that is no
/// longer offered, while Kestrel reports no account identity the host could check and a Kestrel launch carries no record
/// of this authorization, so every Kestrel Fast route is excluded fail-closed.
enum SpawnSpeed {
    /// A follow-up uses the thread as it is. Never carry an explicit Fast assignment onto a different
    /// model or an unbound route. A person turning Fast on or off on the worker is always respected.
    static func deliveryRefusal(to agent: Agent, requested: ServiceTier?, model: String?) -> String? {
        guard agent.serviceTier == .fast, requested == .fast else { return nil }
        guard agent.engine == .codex, let actual = agent.model,
              AgentEngine.codex.qualified(actual) == model,
              actual.hasPrefix("openai/"),
              ServiceTierSupport.tiers(for: .init(provider: "openai", id: String(actual.dropFirst("openai/".count)))).contains(.fast) else {
            return "This Fast worker is no longer on its approved Codex model, so Shepherd will not send follow-up work on Fast. Turn Fast off on that thread or dispatch new work."
        }
        return nil
    }

    static func allowsDelivery(to agent: Agent, requested: ServiceTier?, model: String?) -> Bool {
        deliveryRefusal(to: agent, requested: requested, model: model) == nil
    }

    static func supportsFast(engine: AgentEngine, model: String, listing: ModelListing) -> Bool {
        guard listing.models.contains(model),
              listing.serviceTiers?[model]?.contains(ServiceTier.fast.rawValue) == true else { return false }
        switch engine {
        case .kestrel:
            // No binding the host can verify. Excluded until the harness reports one the host can check.
            return false
        case .codex:
            guard model.hasPrefix("openai/") else { return false }
            let id = String(model.dropFirst("openai/".count))
            guard !id.isEmpty else { return false }
            return ServiceTierSupport.tiers(for: .init(provider: "openai", id: id)).contains(.fast)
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
        let unsupported = AgentStartFailure(message: "Fast requires a listed Codex model offering Fast. Do not retry.")
        guard let model else { throw unsupported }
        let picked = AgentEngine.parse(model)
        // Only Codex routes carry account binding the host can verify (see above): anything else is refused before
        // the harness is even asked, so no listing or approval can authorize it.
        guard picked.engine == .codex,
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
