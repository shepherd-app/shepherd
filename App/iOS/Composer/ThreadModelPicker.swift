import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A thread's model picker from its composer's chip (HarnessPicker boards: PickerPhone, PickerIPad): New thread's picker, over
/// every harness the host has on (`ModelListing.everyHarness`). A pick on the thread's own harness changes its model; one on
/// another switches the thread's harness with it (`HarnessModelPicker.threadModelChange`). Thinking and Speed are the thread's,
/// set as they are tapped. On iPhone it is the sheet's content; on iPad (and an open iPhone Duo) the popover's.
struct ThreadModelPicker: View {
    enum Style { case sheet, popover }

    let style: Style
    let host: MobileHost?
    let store: NativeThreadStore
    let state: ComposerState
    /// The harness the thread runs on.
    let engine: AgentEngine
    /// The thread's agent takes changes (connected and running).
    let live: Bool
    let close: () -> Void
    let openSettings: (AgentEngine) -> Void
    @State private var picker = MobileHarnessPicker()
    @State private var models: HarnessModelPicker?
    @State private var failure: String?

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
    }

    /// The thread's model as the picker lists it: led by its harness, pi's bare.
    private var current: String? {
        guard let model = store.model, !model.isEmpty else { return nil }
        return engine.qualified(model)
    }

    private var canChangeModel: Bool { live && store.supportedActions.contains("setModel") }

    private var settings: HarnessPickerSettings {
        let offersThinking = NativeThinkingLevel.offered(thinking: store.thinking, supportedActions: store.supportedActions, model: store.model,
                                                         listing: state.models, levels: store.thinkingLevels)
        return HarnessPickerSettings(
            thinking: offersThinking ? store.thinkingLevels.map { SHThinkingOption(id: $0.id, title: $0.title, note: $0.note) } : [],
            currentThinking: store.thinking,
            speeds: store.offersServiceTier
                ? store.serviceTiers.map { SHSpeedOption(id: $0.rawValue, title: $0.title, detail: $0.summary, boosted: $0 != .standard) } : [],
            currentSpeed: store.serviceTier.rawValue,
            enabled: live,
            chooseThinking: { [store] level in Task { await store.setThinking(level) } },
            chooseSpeed: { [store] id in
                guard let tier = ServiceTier(rawValue: id) else { return }
                Task { await store.setServiceTier(tier) }
            })
    }

    private func choose(_ id: String) {
        let change = HarnessModelPicker.threadModelChange(for: id, on: engine)
        close()
        Task { [store] in await store.setModel(change) }
    }

    /// The host's catalog: the composer's, else asked for once.
    private func load() async {
        guard let host else { failure = "This host was forgotten."; return }
        let catalog = host.modelCatalogID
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

    private func adopt(_ listing: ModelListing) {
        failure = nil
        let next = HarnessModelPicker(listing: listing.everyHarness)
        if next != models { models = next }
    }
}
