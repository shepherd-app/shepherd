import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Like the Mac's ProjectConversationModel, the owner keeps the picks even before a coordinator runs.
/// A lead keeps them for the next message instead: its transcript is never a target for a native change.
@MainActor
struct ProjectConversationModel {
    var current: String?
    var thinking: String?
    var choose: (String, String?) async -> Bool
    /// An older Project owner cannot save the level; its live coordinator can still take one.
    var chooseThinking: ((String) async -> Bool)?
    var lead: Lead?

    struct Lead {
        var catalog: ModelListing?
        var levels: [NativeThinkingLevel]
        var serviceTier: ServiceTier
        var tiers: [ServiceTier]
        var chooseServiceTier: (ServiceTier) -> Bool
        var load: () async -> ModelListing?
    }

    /// Only an Orchestrator lead has its own catalog. Keep the rows and accepted IDs in sync.
    static func picker(_ source: ModelListing, lead: Lead?, current: String? = nil) -> (listing: ModelListing, models: HarnessModelPicker) {
        if lead != nil { return (source, HarnessModelPicker(entries: HarnessModelPicker.entries(source))) }
        let listing = source.forRunningThread(current: current)
        return (listing, HarnessModelPicker(listing: listing))
    }

    /// Project composers have synthetic references. Prefer the actual agent's engine (nil on a Pi
    /// agent), falling back to the owner's listed model when the agent isn't in the host state.
    static func engine(agent: Agent?, saved: String?) -> AgentEngine {
        if let agent { return agent.engine ?? .pi }
        return saved.map { AgentEngine.parse($0).engine } ?? .pi
    }

    static func liveModel(_ store: NativeThreadStore, engine: AgentEngine) -> String? {
        guard let model = store.model, !model.isEmpty else { return nil }
        // An optimistic cross-harness change already carries its destination prefix.
        let parsed = AgentEngine.parse(model)
        return parsed.model == model ? engine.qualified(model) : parsed.engine.qualified(parsed.model)
    }

    private func serving(_ store: NativeThreadStore) -> Bool {
        lead == nil && store.ready && store.supportedActions.contains("setModel")
    }

    /// When paused the owner’s saved selection, not the previous coordinator, drives the chip.
    func shownHarness(_ store: NativeThreadStore, engine: AgentEngine) -> AgentEngine {
        if !serving(store), let saved = NativeModelChoices.selectedHarness(current) { return saved }
        return engine
    }

    func modelID(_ store: NativeThreadStore, engine: AgentEngine) -> String? {
        let live = Self.liveModel(store, engine: engine)
        return serving(store) ? live ?? current : current ?? live
    }

    func shownThinking(_ store: NativeThreadStore) -> String? {
        store.savingThinking ?? (serving(store) ? store.thinking : thinking ?? store.thinking)
    }

    func levels(_ store: NativeThreadStore, engine: AgentEngine, listing: ModelListing?, allLevels: Bool) -> [NativeThinkingLevel] {
        if let lead { return lead.levels }
        if serving(store) {
            let id = modelID(store, engine: engine)
            let levels = NativeThinkingLevel.live(store.thinkingLevels, engine: engine, catalog: id.flatMap { listing?.thinkingLevels?[$0] })
            return NativeThinkingLevel.offered(thinking: store.thinking, supportedActions: store.supportedActions,
                                               model: id, listing: listing, levels: levels, reported: store.snapshot?.thinkingLevels != nil) ? levels : []
        }
        guard chooseThinking != nil else { return [] }
        guard let id = modelID(store, engine: engine), let listing, listing.models.contains(id) else { return NativeThinkingLevel.fallback }
        let levels = ThinkingLevel.offered(model: id, listing: listing, hostTakesAllLevels: allLevels)
        return levels.contains(where: { $0 != .off }) ? NativeThinkingLevel.levels(levels.map(\.rawValue)) : []
    }

    /// Save the model and any changed level together. A refusal leaves the live coordinator alone;
    /// its store checks readiness and action support again after the save.
    static func pickModel(_ id: String, conversation: Self?, store: NativeThreadStore, engine: AgentEngine,
                          listing: ModelListing, allLevels: Bool) async {
        guard listing.models.contains(id) else { return }
        if let conversation {
            guard await conversation.saveModel(id, store: store, listing: listing, allLevels: allLevels), conversation.lead == nil else { return }
        }
        await store.setModel(HarnessModelPicker.threadModelChange(for: id, on: engine))
    }

    private func saveModel(_ id: String, store: NativeThreadStore, listing: ModelListing, allLevels: Bool) async -> Bool {
        var changed: String?
        if lead == nil, chooseThinking != nil, let level = shownThinking(store).flatMap(ThinkingLevel.init(rawValue:)) {
            let offered = ThinkingLevel.offered(model: id, listing: listing, hostTakesAllLevels: allLevels)
            let clamped = level.clamped(to: offered)
            if clamped != level { changed = clamped.rawValue }
        }
        return await choose(id, changed)
    }

    func pickThinking(_ level: String, store: NativeThreadStore) async {
        guard let chooseThinking else {
            if lead == nil { await store.setThinking(level) }
            return
        }
        await store.setThinking(level, live: lead == nil, savingFirst: { await chooseThinking($0) })
    }
}
