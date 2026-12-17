import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The lead's conversation in the thread's own composer, operated as a person does on a host that negotiated
/// `orchestrators.composer.v1`: an image-only send, the model picker with its thinking level and speed, Stop, drafts and images
/// that stay with their lead across a switch, a callback from a lead that is no longer open, and an older host that takes text only.
/// The host answers from one record (`Record`), so each screen checks what it was actually sent.
@MainActor
enum OrchestratorComposerFixtures {
    /// What the host was sent, and the leads it holds. Read and written from the host's connection threads.
    final class Record: @unchecked Sendable {
        struct Sent: Equatable {
            var lead: OrchestratorID
            var text: String
            var images: Int
            var model: String?
            var thinking: String?
            var tier: ServiceTier?
            var compose: Bool
        }

        private let lock = NSLock()
        private var all: [Sent] = []
        private var summaries: [OrchestratorSummary]
        private var entries: [OrchestratorID: [OrchestratorEntry]]

        init(leads: [OrchestratorSummary], entries: [OrchestratorID: [OrchestratorEntry]]) {
            summaries = leads
            self.entries = entries
        }

        var sent: [Sent] { lock.withLock { all } }
        var leads: [OrchestratorSummary] { lock.withLock { summaries } }
        func read(_ lead: OrchestratorID) -> OrchestratorResult {
            lock.withLock { OrchestratorResult(leads: summaries, entries: entries[lead] ?? []) }
        }

        /// The host accepts the message, records the lead's picks and answers with the lead as it now stands.
        func accept(_ sent: Sent) -> OrchestratorResult {
            lock.withLock {
                all.append(sent)
                var entry = OrchestratorEntry(kind: .person, text: sent.text)
                if sent.images > 0 { entry.imageCount = sent.images }
                entries[sent.lead, default: []].append(entry)
                guard let index = summaries.firstIndex(where: { $0.id == sent.lead }) else { return OrchestratorResult() }
                summaries[index].revision += 1
                if let model = sent.model {
                    summaries[index].model = model
                    summaries[index].thinking = sent.thinking
                    summaries[index].serviceTier = sent.tier
                }
                return OrchestratorResult(leads: [summaries[index]])
            }
        }
    }

    private static let models = ["anthropic/claude-opus", "anthropic/claude-sonnet", "openai/gpt-5"]

    /// A host whose lead composer is negotiated (or not, as an older host), with a real listing: a model without images, one
    /// without thinking, a speed tier for one, all answered by `listModels`.
    private static func host(_ record: Record, composer: Bool) -> FixtureHostData {
        var host = FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState())
        host.capabilities = host.defaultCapabilities + [RemoteProtocol.orchestratorsCapability]
            + (composer ? [RemoteProtocol.orchestratorComposerCapability] : [])
        host.models = models
        host.defaultModel = models[0]
        host.withoutThinking = ["openai/gpt-5"]
        host.withoutImages = ["openai/gpt-5"]
        host.serviceTiers = ["openai/gpt-5": ["standard", "fast"]]
        host.reply = { request in
            guard case .orchestrators(let id, let op) = request else { return nil }
            switch op {
            case .list: return .orchestrators(id: id, result: .init(leads: record.leads))
            case .read(let lead): return .orchestrators(id: id, result: record.read(lead))
            case .history: return .orchestrators(id: id, result: .init())
            default: return nil
            }
        }
        host.accepts = { request in
            guard case .orchestrators(let id, let op) = request else { return nil }
            switch op {
            case .message(let lead, _, _, let text):
                return .orchestrators(id: id, result: record.accept(.init(lead: lead, text: text, images: 0, compose: false)))
            case .compose(let lead, _, _, let text, let images, let model, let thinking, let tier) where composer:
                return .orchestrators(id: id, result: record.accept(.init(lead: lead, text: text, images: images.count, model: model,
                                                                          thinking: thinking, tier: tier, compose: true)))
            default: return nil
            }
        }
        return host
    }

    private static func check(_ ok: Bool, _ what: String) { TriggerFlowCheck.check(ok, what) }

    private static func client(_ app: MobileApp) -> OrchestratorClient? { app.orchestrators.session(FixtureData.studio)?.client }

    private static func attach(_ app: MobileApp, to lead: OrchestratorID, name: String) async {
        guard let session = app.orchestrators.session(FixtureData.studio),
              let image = NewThreadFixtures.image(.systemTeal, name: name) else {
            check(false, "an image to attach")
            return
        }
        await session.composer(for: lead).attach([(image.image.data, image.name)])
    }

    /// Opens the lead, waits for its conversation and for the listing the model chip and the images read.
    private static func open(_ app: MobileApp, _ lead: OrchestratorSummary, last: UUID?, listing: Bool) async {
        await OrchestratorFixtures.openLead(app, lead, last: last)
        await FixtureCheck.wait("the composer is drawn", seconds: 8) { TriggerFlowCheck.element("Message to agent") != nil }
        if listing {
            await FixtureCheck.wait("the host's model listing is read", seconds: 8) { client(app)?.catalog != nil }
            await FixtureCheck.wait("the model chip is drawn", seconds: 8) { TriggerFlowCheck.element("Model, ", prefix: true) != nil }
        }
    }

    /// Presses a row of the picker and waits for the client to say it took.
    private static func openPicker() async {
        await OrchestratorFixtures.press(anyOf: ["Model, "], prefix: true, "Open the model picker") {
            TriggerFlowCheck.element("Cancel") != nil
        }
    }

    // In a half-height sheet the reasoning levels can take the entire visible list.
    // Scroll the sheet, not the conversation behind it, until the requested row is on screen.
    private static func pick(_ label: String, prefix: Bool = true, until applied: () -> Bool) async {
        func list(in view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView { return list }
            for subview in view.subviews { if let list = list(in: subview) { return list } }
            return nil
        }
        await FixtureCheck.wait("Reveal \(label)", seconds: 8) {
            if TriggerFlowCheck.element(label, prefix: prefix) != nil { return true }
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows where !window.isHidden {
                    guard let sheet = window.rootViewController?.presentedViewController,
                          sheet.transitionCoordinator == nil, let list = list(in: sheet.view) else { continue }
                    let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
                    if end > list.contentOffset.y {
                        list.setContentOffset(CGPoint(x: 0, y: min(end, list.contentOffset.y + 90)), animated: false)
                    }
                }
            }
            return false
        }
        await OrchestratorFixtures.press(anyOf: [label], prefix: prefix, "\"\(label)\" is applied", until: applied)
    }

    static let screens: [FixtureScreen] = {
        let atlas = OrchestratorSummary(name: "Atlas delivery", revision: 4, working: 1)
        let harbor = OrchestratorSummary(name: "Harbor release", revision: 2)
        let greeting = OrchestratorEntry(kind: .lead, text: "Tell me what you want checked and I will bring in the right engineer.")
        let other = OrchestratorEntry(kind: .lead, text: "The release notes are ready for your review.")
        func record() -> Record {
            Record(leads: [atlas, harbor], entries: [atlas.id: [greeting], harbor.id: [other]])
        }

        let sendRecord = record()
        let switchRecord = record()
        let olderRecord = record()

        return [
            // The full composer: image-only send, the picker's model, thinking level and speed, then Stop.
            FixtureScreen(name: "orchestrator-composer", hosts: [host(sendRecord, composer: true)], tab: .projects, prepare: { app in
                await open(app, atlas, last: greeting.id, listing: true)
                guard let client = client(app) else { return check(false, "the host's client") }
                check(TriggerFlowCheck.element("Attach images") != nil, "the + offers images for the lead's default model")
                check(TriggerFlowCheck.element("Stop") != nil, "Stop is Send's corner while the lead works and nothing is typed")

                // An image alone is a message; nothing is typed.
                await attach(app, to: atlas.id, name: "reconnect-screenshot")
                await FixtureCheck.wait("the image waits beside the field", seconds: 8) {
                    app.orchestrators.session(FixtureData.studio)?.composer(for: atlas.id).attachments.count == 1
                }
                await OrchestratorFixtures.press(anyOf: ["Send"], "the host took the image") { sendRecord.sent.count == 1 }
                let first = sendRecord.sent.first
                check(first?.compose == true && first?.images == 1 && first?.text.isEmpty == true && first?.model == nil,
                      "an image alone is sent as a compose with no model pick")
                await FixtureCheck.wait("the accepted image left the composer", seconds: 8) {
                    app.orchestrators.session(FixtureData.studio)?.composer(for: atlas.id).attachments.isEmpty == true
                }
                await FixtureCheck.wait("the transcript shows the image count", seconds: 8) { TriggerFlowCheck.element("1 image", prefix: true) != nil }

                // The picker: a model with thinking, then a level.
                await openPicker()
                await pick("anthropic/claude-sonnet") {
                    client.composerModel == "anthropic/claude-sonnet" && TriggerFlowCheck.element("Cancel") == nil
                }
                await openPicker()
                await FixtureCheck.wait("the thinking section is offered", seconds: 8) { TriggerFlowCheck.element("Thinking") != nil }
                await pick("High", until: { client.composerThinking == "high" })
                check(client.supportsComposer && client.catalog?.models == models, "the picker lists the host's real models")
                await OrchestratorFixtures.press(anyOf: ["Cancel"], "Close the picker") {
                    TriggerFlowCheck.element("Cancel") == nil
                }

                // A model that takes speed but no images and no thinking: the pick follows to the next message.
                await openPicker()
                await pick("openai/gpt-5") {
                    client.composerModel == "openai/gpt-5" && TriggerFlowCheck.element("Cancel") == nil
                }
                check(client.composerThinking == nil, "a model without thinking drops the level")
                check(!client.acceptsImages, "the model without images turns attachments off")
                await FixtureCheck.wait("the + goes with the images", seconds: 8) { TriggerFlowCheck.element("Attach images") == nil }
                await openPicker()
                await FixtureCheck.wait("the speed section is offered", seconds: 8) { TriggerFlowCheck.element("Speed") != nil }
                await pick("Fast", until: { client.composerServiceTier == .fast })
                await OrchestratorFixtures.press(anyOf: ["Cancel"], "Close the picker") {
                    TriggerFlowCheck.element("Cancel") == nil
                }

                // The next message carries the picks; Stop stays a word to the lead.
                client.composerStore(for: atlas.id).draft = "Use the faster model for the replay"
                await OrchestratorFixtures.press(anyOf: ["Send"], "the host took the picks") { sendRecord.sent.count == 2 }
                let second = sendRecord.sent.last
                check(second?.compose == true && second?.model == "openai/gpt-5" && second?.thinking == nil && second?.tier == .fast
                      && second?.images == 0, "the next message carries the model and speed")
                await FixtureCheck.wait("the pick is the lead's now", seconds: 8) {
                    client.draft.isEmpty && client.composerModel == "openai/gpt-5" && client.composerServiceTier == .fast
                }
                await OrchestratorFixtures.press(anyOf: ["Stop"], "Stop reached the lead") { sendRecord.sent.last?.text == "stop" }
                check(sendRecord.sent.last?.lead == atlas.id && sendRecord.sent.last?.compose == false, "Stop is a plain message to this lead")
            }),

            // Drafts and images stay with their lead; a callback of the lead left behind reaches nobody.
            FixtureScreen(name: "orchestrator-composer-switch", hosts: [host(switchRecord, composer: true)], tab: .projects, prepare: { app in
                await open(app, atlas, last: greeting.id, listing: true)
                guard let client = client(app), let session = app.orchestrators.session(FixtureData.studio) else {
                    return check(false, "the host's client")
                }
                client.composerStore(for: atlas.id).draft = "Check the badge count"
                await attach(app, to: atlas.id, name: "badge")
                await FixtureCheck.wait("the image waits beside the field", seconds: 8) { session.composer(for: atlas.id).attachments.count == 1 }
                // The composer a screen built while Atlas was open: its callbacks keep meaning Atlas.
                guard let stale = app.orchestrators.composer(host: FixtureData.studio, lead: atlas.id), let conversation = stale.conversation else {
                    return check(false, "Atlas's composer")
                }

                app.orchestrators.select(harbor.id, host: FixtureData.studio)
                await FixtureCheck.wait("Harbor's conversation is open", seconds: 8) {
                    client.selected == harbor.id && client.thread?.entries.last?.id == other.id
                }
                check(client.draft.isEmpty && session.composer(for: harbor.id).attachments.isEmpty, "Harbor starts from its own, empty composer")
                client.composerStore(for: harbor.id).draft = "Is the release signed?"

                // Late callbacks from Atlas's screen: nothing is sent, picked or applied for Harbor, and Atlas's own words stay.
                let late = await conversation.send("Atlas words, late", [])
                check(!late && switchRecord.sent.isEmpty, "a send from the lead left behind goes nowhere")
                let pickedModel = await conversation.chooseModel("anthropic/claude-sonnet")
                check(!pickedModel && client.composerModel == "anthropic/claude-opus", "a model pick from the lead left behind changes nothing")
                let pickedThinking = conversation.models?.chooseThinking("high") ?? true
                let pickedSpeed = conversation.models?.chooseServiceTier(.fast) ?? true
                check(!pickedThinking && !pickedSpeed && client.composerThinking == nil && client.composerServiceTier == .standard,
                      "a thinking or speed pick from the lead left behind changes nothing")
                check(client.composerStore(for: harbor.id).draft == "Is the release signed?", "Harbor's draft is untouched")

                // Back to Atlas: its words and image are where they were, and Harbor's are kept.
                app.orchestrators.select(atlas.id, host: FixtureData.studio)
                await FixtureCheck.wait("Atlas is open again", seconds: 8) { client.selected == atlas.id }
                check(client.draft == "Check the badge count" && session.composer(for: atlas.id).attachments.count == 1,
                      "Atlas keeps its draft and its image")
                check(client.composerStore(for: harbor.id).draft == "Is the release signed?", "Harbor keeps its draft")
                await OrchestratorFixtures.press(anyOf: ["Send"], "the host took Atlas's message") { switchRecord.sent.count == 1 }
                check(switchRecord.sent.first?.lead == atlas.id && switchRecord.sent.first?.images == 1
                      && switchRecord.sent.first?.text == "Check the badge count", "only Atlas got its words and image")
            }),

            // An older host: text goes as it always did, and nothing offers what it cannot take.
            FixtureScreen(name: "orchestrator-composer-older-host", hosts: [host(olderRecord, composer: false)], tab: .projects, prepare: { app in
                await open(app, atlas, last: greeting.id, listing: false)
                guard let client = client(app) else { return check(false, "the host's client") }
                check(!client.supportsComposer && client.catalog == nil, "the host did not negotiate the composer")
                check(TriggerFlowCheck.element("Model, ", prefix: true) == nil, "no model chip where the lead's model cannot be chosen")
                check(TriggerFlowCheck.element("Attach images") == nil, "no + where images cannot be sent")
                client.composerStore(for: atlas.id).draft = "Words only"
                await OrchestratorFixtures.press(anyOf: ["Send"], "the host took the words") { olderRecord.sent.count == 1 }
                check(olderRecord.sent.first?.compose == false && olderRecord.sent.first?.text == "Words only", "text goes as a plain message")
            }),
        ]
    }()
}
