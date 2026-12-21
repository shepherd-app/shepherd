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

    /// Projects (workers too) take the owner's own model IDs, not the switchable harnesses advertised
    /// for ordinary threads. Derive the tabs from those entries only, including in search and Recent.
    static func picker(_ listing: ModelListing) -> HarnessModelPicker {
        HarnessModelPicker(entries: HarnessModelPicker.entries(listing))
    }

    private func serving(_ store: NativeThreadStore) -> Bool {
        lead == nil && store.ready && store.supportedActions.contains("setModel")
    }

    func modelID(_ store: NativeThreadStore) -> String? {
        serving(store) ? store.model ?? current : current ?? store.model
    }

    func shownThinking(_ store: NativeThreadStore) -> String? {
        serving(store) ? store.thinking : thinking ?? store.thinking
    }

    func levels(_ store: NativeThreadStore, listing: ModelListing?, allLevels: Bool) -> [NativeThinkingLevel] {
        if let lead { return lead.levels }
        if serving(store) {
            return NativeThinkingLevel.offered(thinking: store.thinking, supportedActions: store.supportedActions,
                                               model: store.model, listing: listing, levels: store.thinkingLevels) ? store.thinkingLevels : []
        }
        guard chooseThinking != nil else { return [] }
        guard let id = modelID(store), let listing, listing.models.contains(id) else { return NativeThinkingLevel.fallback }
        let levels = ThinkingLevel.offered(model: id, listing: listing, hostTakesAllLevels: allLevels)
        return levels.contains(where: { $0 != .off }) ? NativeThinkingLevel.levels(levels.map(\.rawValue)) : []
    }

    /// Save the model and any changed level together. A refusal leaves the live coordinator alone;
    /// its store checks readiness and action support again after the save.
    func pickModel(_ id: String, store: NativeThreadStore, listing: ModelListing, allLevels: Bool) async {
        guard listing.models.contains(id) else { return }
        var changed: String?
        if lead == nil, chooseThinking != nil, let level = shownThinking(store).flatMap(ThinkingLevel.init(rawValue:)) {
            let offered = ThinkingLevel.offered(model: id, listing: listing, hostTakesAllLevels: allLevels)
            let clamped = level.clamped(to: offered)
            if clamped != level { changed = clamped.rawValue }
        }
        guard await choose(id, changed), lead == nil else { return }
        await store.setModel(id)
    }

    func pickThinking(_ level: String, store: NativeThreadStore) async {
        if let chooseThinking, !(await chooseThinking(level)) { return }
        if lead == nil { await store.setThinking(level) }
    }
}
