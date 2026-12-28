import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// New thread's picker (PickerPhone, PickerIPad), from a composer's model chip. Project conversations
/// and workers switch harnesses like ordinary threads. Only Orchestrator leads have a separate catalog.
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
    /// The thread couldn't start: a pick starts it on that model, rather than change a running agent's.
    var startsOn: ((String) -> Void)? = nil
    @State private var picker = MobileHarnessPicker()
    @State private var models: HarnessModelPicker?
    @State private var listing: ModelListing?
    @State private var failure: String?

    private var conversation: ProjectConversationModel? { project?.conversation?.model }
    private var allLevels: Bool { host?.supports(RemoteProtocol.thinkingLevelsCapability) == true }

    var body: some View {
        Group {
            if let failure {
                VStack {
                    if style == .sheet {
                        Button("Done", action: close)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(SH.Space.l)
                    }
                    SHEmptyState(Text("Models unavailable"), message: failure)
                        .frame(idealWidth: style == .popover ? SHHarnessPickerMetrics.width : nil)
                }
            } else {
                switch style {
                case .sheet:
                    HarnessModelSheet(picker: picker, models: models, current: current, host: host?.id, settings: settings,
                                      modelEnabled: canChangeModel, choose: choose, openSettings: openSettings, retry: retry)
                case .popover:
                    HarnessModelPopover(picker: picker, models: models, current: current, host: host?.id, settings: settings,
                                        modelEnabled: canChangeModel, choose: choose, openSettings: openSettings, retry: retry, close: close)
                }
            }
        }
        .task(id: host?.modelCatalogID) { await load() }
        .onChange(of: conversation?.lead?.catalog) { _, catalog in if let catalog { adopt(catalog) } }
    }

    private var current: String? {
        if let conversation { return conversation.modelID(store, engine: engine) }
        return ProjectConversationModel.liveModel(store, engine: engine) ?? store.startProblem?.cause?.listedModel
    }

    private var canChangeModel: Bool {
        guard live else { return false }
        if startsOn != nil { return true }
        if project?.conversation != nil { return conversation != nil }
        return store.supportedActions.contains("setModel")
    }

    private var levels: [NativeThinkingLevel] {
        if startsOn != nil { return [] }
        if let conversation { return conversation.levels(store, engine: engine, listing: listing, allLevels: allLevels) }
        let catalog = listing ?? state.models
        let levels = NativeThinkingLevel.live(store.thinkingLevels, engine: engine, catalog: current.flatMap { catalog?.thinkingLevels?[$0] })
        let offered = NativeThinkingLevel.offered(thinking: store.thinking, supportedActions: store.supportedActions, model: current,
                                                  listing: catalog, levels: levels, reported: store.snapshot?.thinkingLevels != nil)
        return offered ? levels : []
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
                Task.immediate {
                    if let conversation { await conversation.pickThinking(level, store: store) }
                    else { await store.setThinking(level) }
                }
            },
            chooseSpeed: { [store] id in
                guard let tier = ServiceTier(rawValue: id) else { return }
                if let lead { _ = lead.chooseServiceTier(tier) }
                else { Task.immediate { await store.setServiceTier(tier) } }
            })
    }

    private func choose(_ id: String) {
        guard canChangeModel, let listing, listing.models.contains(id) else { return }
        close()
        if let startsOn { startsOn(id); return }
        Task {
            await ProjectConversationModel.pickModel(id, conversation: conversation, store: store, engine: engine,
                                                     listing: listing, allLevels: allLevels)
        }
    }

    /// A lead's picks are checked against its own client catalog, never a host-cache substitute.
    private func load() async {
        guard let host else { failure = "This host was forgotten."; return }
        let catalog = host.modelCatalogID
        if let lead = conversation?.lead {
            var known = lead.catalog
            if known == nil {
                let last = ComposerStates.shared.known[host.id]
                if let last { adopt(last) }
                known = await lead.load() ?? last
            }
            guard host.modelCatalogID == catalog, !Task.isCancelled else { return }
            guard let known else { failure = "\(host.name) lists no models."; return }
            adopt(known)
            return
        }
        if let cached = ComposerStates.shared.models(host: host.id, session: catalog) {
            adopt(cached)
            return
        }
        // What the host last listed shows while it is asked again.
        let known = ComposerStates.shared.known[host.id]
        if let known { adopt(known) }
        guard host.connectedClient != nil else {
            if known == nil { failure = "\(host.name) is offline." }
            return
        }
        do {
            let listing = try await ComposerStates.shared.read(host)
            guard host.modelCatalogID == catalog, !Task.isCancelled else { return }
            adopt(listing)
        } catch {
            guard host.modelCatalogID == catalog, !Task.isCancelled, known == nil else { return }
            failure = String(describing: error)
        }
    }

    /// Try again. With no answer the page stays as it is.
    private func retry() async {
        guard let host, let listing = await ComposerStates.shared.retryListing(for: host), !Task.isCancelled else { return }
        adopt(listing)
    }

    private func adopt(_ source: ModelListing) {
        failure = nil
        if conversation?.lead == nil { state.adoptModels(source) }
        let (listing, next) = ProjectConversationModel.picker(source, lead: conversation?.lead, current: conversation == nil && engine == .muse ? current : nil)
        self.listing = listing
        if next != models { models = next }
    }
}
