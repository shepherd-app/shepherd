import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// New thread's picker (PickerPhone, PickerIPad), from a composer's model chip. An ordinary thread can switch harnesses.
/// A Project conversation or worker keeps its owner's catalog and actions, with the same search, Recent and pinned settings.
struct ThreadModelPicker: View {
    enum Style { case sheet, popover }

    let style: Style
    let host: MobileHost?
    let store: NativeThreadStore
    let state: ComposerState
    let engine: AgentEngine
    let project: ProjectComposerTarget?
    let live: Bool
    let close: () -> Void
    let openSettings: (AgentEngine) -> Void
    @State private var picker = MobileHarnessPicker()
    @State private var models: HarnessModelPicker?
    @State private var listing: ModelListing?
    @State private var failure: String?

    private var conversation: ProjectConversationModel? { project?.conversation?.model }
    private var allLevels: Bool { host?.supports(RemoteProtocol.thinkingLevelsCapability) == true }

    var body: some View {
        Group {
            if let failure {
                SHEmptyState(Text("Models unavailable"), message: failure)
                    .frame(idealWidth: style == .popover ? SHHarnessPickerMetrics.width : nil)
            } else {
                switch style {
                case .sheet:
                    HarnessModelSheet(picker: picker, models: models, current: current, host: host?.id, settings: settings,
                                      modelEnabled: canChangeModel, choose: choose, openSettings: openSettings)
                case .popover:
                    HarnessModelPopover(picker: picker, models: models, current: current, host: host?.id, settings: settings,
                                        modelEnabled: canChangeModel, choose: choose, openSettings: openSettings, close: close)
                }
            }
        }
        .task(id: host?.modelCatalogID) { await load() }
        .onChange(of: conversation?.lead?.catalog) { _, catalog in if let catalog { adopt(catalog) } }
    }

    private var current: String? {
        if let conversation { return conversation.modelID(store) }
        guard let model = store.model, !model.isEmpty else { return nil }
        return project == nil ? engine.qualified(model) : model
    }

    private var canChangeModel: Bool {
        guard live else { return false }
        if project?.conversation != nil { return conversation != nil }
        return store.supportedActions.contains("setModel")
    }

    private var levels: [NativeThinkingLevel] {
        if let conversation { return conversation.levels(store, listing: listing, allLevels: allLevels) }
        let offered = NativeThinkingLevel.offered(thinking: store.thinking, supportedActions: store.supportedActions, model: store.model,
                                                  listing: listing ?? state.models, levels: store.thinkingLevels)
        return offered ? store.thinkingLevels : []
    }

    private var settings: HarnessPickerSettings {
        let lead = conversation?.lead
        let tiers = lead?.tiers ?? (store.offersServiceTier ? store.serviceTiers : [])
        return HarnessPickerSettings(
            thinking: levels.map { SHThinkingOption(id: $0.id, title: $0.title, note: $0.note) },
            currentThinking: conversation?.shownThinking(store) ?? store.thinking,
            speeds: tiers.count > 1 ? tiers.map { SHSpeedOption(id: $0.rawValue, title: $0.title, detail: $0.summary, boosted: $0 != .standard) } : [],
            currentSpeed: (lead?.serviceTier ?? store.serviceTier).rawValue,
            enabled: live,
            chooseThinking: { [conversation, store] level in
                Task {
                    if let conversation { await conversation.pickThinking(level, store: store) }
                    else { await store.setThinking(level) }
                }
            },
            chooseSpeed: { [store] id in
                guard let tier = ServiceTier(rawValue: id) else { return }
                if let lead { _ = lead.chooseServiceTier(tier) }
                else { Task { await store.setServiceTier(tier) } }
            })
    }

    private func choose(_ id: String) {
        guard canChangeModel, let listing, listing.models.contains(id) else { return }
        close()
        if let conversation {
            Task { await conversation.pickModel(id, store: store, listing: listing, allLevels: allLevels) }
        } else {
            let change = project == nil ? HarnessModelPicker.threadModelChange(for: id, on: engine) : id
            Task { [store] in await store.setModel(change) }
        }
    }

    /// A lead's picks are checked against its own client catalog, never a host-cache substitute.
    private func load() async {
        guard let host else { failure = "This host was forgotten."; return }
        let catalog = host.modelCatalogID
        if let lead = conversation?.lead {
            var known = lead.catalog
            if known == nil { known = await lead.load() }
            guard host.modelCatalogID == catalog, !Task.isCancelled else { return }
            guard let known else { failure = "\(host.name) lists no models."; return }
            adopt(known)
            return
        }
        if let cached = ComposerStates.shared.models(host: host.id, session: catalog) {
            adopt(cached)
            return
        }
        guard let client = host.connectedClient else { failure = "\(host.name) is offline."; return }
        do {
            let listing = try await client.listModels()
            guard host.modelCatalogID == catalog, !Task.isCancelled else { return }
            ComposerStates.shared.setModels(listing, host: host.id, session: catalog)
            adopt(listing)
        } catch {
            guard host.modelCatalogID == catalog, !Task.isCancelled else { return }
            failure = String(describing: error)
        }
    }

    private func adopt(_ source: ModelListing) {
        failure = nil
        let listing = project == nil ? source.everyHarness : source
        self.listing = listing
        let next = project == nil ? HarnessModelPicker(listing: listing) : ProjectConversationModel.picker(listing)
        if next != models { models = next }
    }
}
