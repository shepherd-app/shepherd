import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The lead's conversation in the thread's own composer (`ThreadComposer`), as a Project's conversation is
/// (`ProjectComposerTarget`): the field, images, dictation, model picker and Send are the thread's. What differs is only where a
/// lead's words go: `OrchestratorClient.send(to:text:images:)`, which names the lead, so nothing sent or picked from a screen that
/// has since moved to another lead reaches that lead, and never an engineer, an ordinary thread or a legacy Project.
extension MobileOrchestrators {
    /// The key the composer's own state (focus, dictation) is kept under for a lead: no ordinary thread has it.
    static func composerRef(host: UUID, lead: OrchestratorID) -> AgentRef {
        AgentRef(host: host, agent: OrchestratorComposerPolicy.agent(lead))
    }

    /// The composer for `lead`'s conversation on `host`; nil when the host has no session or `lead` is no longer the open one.
    func composer(host: UUID, lead: OrchestratorID) -> ProjectComposerTarget? {
        guard let session = session(host), session.client.selected == lead else { return nil }
        let client = session.client
        let catalog = client.catalog
        let model = client.composerModel
        let summary = client.leads.first { $0.id == lead }
        let takesPicks = client.supportsComposer
        let connected = owner(host)?.connected == true
        // A pick is for the lead it was made on: a callback that outlives this screen's lead changes nothing for another.
        let models = ProjectComposerTarget.Models(
            catalog: catalog, thinking: client.composerThinking,
            levels: OrchestratorComposerPolicy.menu(levels: OrchestratorComposerPolicy.levels(model: model, catalog: catalog)),
            chooseThinking: { [client] level in client.selected == lead && client.chooseThinking(level) },
            serviceTier: client.composerServiceTier, tiers: client.offeredServiceTiers,
            chooseServiceTier: { [client] tier in client.selected == lead && client.chooseServiceTier(tier) },
            load: { [client] in
                await client.loadCatalog()
                return client.catalog
            })
        return ProjectComposerTarget(
            store: client.composerStore(for: lead), composer: session.composer(for: lead),
            placeholder: "Follow up…", enabled: connected, failure: nil,
            conversation: .init(
                send: { [weak self, client] text, images in
                    guard self?.session(host)?.client === client,
                          await client.send(to: lead, text: text, images: images) else { return false }
                    // A replacement connection inherited the attachments and a copy of the draft.
                    // Leave both for its idempotent retry, even if this old connection now answers.
                    guard let session = self?.session(host), session.client === client else { return false }
                    session.accepted(lead)
                    return true
                },
                carriesImages: client.acceptsImages,
                model: model,
                // The thinking level that goes with the new model is the client's to keep or clamp (`chooseModel`).
                chooseModel: { [client] id in client.selected == lead && client.chooseModel(id, thinking: nil) },
                offersModel: takesPicks && model != nil,
                models: takesPicks ? models : nil,
                stop: .init(running: OrchestratorComposerPolicy.running(summary),
                            perform: { [client] in _ = await client.send(to: lead, text: "stop", images: []) }),
                bypassesSending: { [client] text in
                    OrchestratorComposerPolicy.isStop(text, initiatives: client.thread?.initiatives ?? [])
                }))
    }
}

/// The conversation's composer, rebuilt as the host's read, catalog and picks change, and one per lead: its focus, its typed text
/// and its dictation belong to the lead they started on, and a lead opened later starts from its own.
struct OrchestratorComposerHost: View {
    let host: UUID
    let client: OrchestratorClient
    @Environment(MobileOrchestrators.self) private var store

    var body: some View {
        if let lead = client.selected, let target = store.composer(host: host, lead: lead) {
            ThreadComposer(ref: MobileOrchestrators.composerRef(host: host, lead: lead), project: target)
                .id(lead)
        }
    }
}
