import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The lead's composer without a simulator: what its controls decide from the host's read and listing (`OrchestratorComposerPolicy`),
/// the message count under a person's line, and the client contract the thread's composer is wired to - an image alone, picks that
/// follow the next message, a send for a lead that is no longer open going nowhere, and a typed stop never held behind a message.
@main
struct OrchestratorComposerCheck {
    @MainActor
    static func main() async {
        typealias Policy = OrchestratorComposerPolicy
        let replay = OrchestratorInitiative(title: "Replay")
        for text in ["stop", "  Stop the team ", "STOP EVERYTHING", "Stop Replay"] {
            precondition(Policy.isStop(text, initiatives: [replay]))
        }
        for text in ["stopwatch", "please stop", "Stop using tabs in the config", "Resume Replay", "Stop the cleanup"] {
            precondition(!Policy.isStop(text, initiatives: [replay]))
        }
        precondition(!Policy.isStop("Stop Replay", initiatives: []))
        precondition(!Policy.isStop("Stop Replay", initiatives: [replay, .init(title: "REPLAY")]))
        precondition(Policy.agent(OrchestratorID(rawValue: "a")) != Policy.agent(OrchestratorID(rawValue: "b")),
                     "Each lead has its own composer key")
        precondition(Policy.agent(OrchestratorID(rawValue: "a")).rawValue.hasPrefix("orchestrator:"), "No ordinary thread has the key")

        let opus = "anthropic/claude-opus", gpt = "openai/gpt-5"
        let listing = ModelListing(models: [opus, "anthropic/claude-sonnet", gpt], defaultModel: opus, withoutThinking: [gpt],
                                   serviceTiers: [gpt: ["standard", "fast"]], withoutImages: [gpt])
        precondition(Policy.levels(model: opus, catalog: nil).isEmpty, "No levels before the listing is read")
        precondition(Policy.levels(model: gpt, catalog: listing).isEmpty, "A model without reasoning takes none")
        precondition(Policy.levels(model: nil, catalog: listing).contains("high"), "The default model takes the standard levels")
        precondition(Policy.menu(levels: []).isEmpty && Policy.menu(levels: ["off"]).isEmpty, "Off alone is no menu")
        precondition(Policy.menu(levels: ["off", "high"]).map(\.id) == ["off", "high"], "The menu keeps pi's order")
        var solo = OrchestratorSummary(name: "Atlas")
        solo.leadBusy = true
        precondition(Policy.running(solo), "Stop works while the lead is thinking before any engineer starts")
        let lead = OrchestratorSummary(name: "Atlas", working: 2)
        precondition(Policy.running(lead) && !Policy.running(nil), "Stop is offered while the lead has engineers working")
        precondition(!Policy.running(OrchestratorSummary(name: "Atlas", working: 2, stopped: true)) && !Policy.running(OrchestratorSummary(name: "Atlas")),
                     "Not while it is stopped or idle")
        precondition(Policy.imageLabel(nil) == nil && Policy.imageLabel(0) == nil && Policy.imageLabel(1) == "1 image"
                     && Policy.imageLabel(3) == "3 images", "A line says how many images it carried, or nothing")

        var accepted = OrchestratorEntry(kind: .person, text: "")
        accepted.imageCount = 2
        let line = OrchestratorPresentation.lines(OrchestratorResult(entries: [accepted]))
        precondition(line.first?.images == 2 && line.first?.text.isEmpty == true, "An image-only message keeps its count and no words")

        // The client contract.
        let a = OrchestratorSummary(name: "Atlas", revision: 1), b = OrchestratorSummary(name: "Harbor", revision: 1)
        var requests: [OrchestratorRequest] = []
        var gate: CheckedContinuation<Void, Never>?
        var summaries = [a, b]
        let client = OrchestratorClient(transport: { request in
            requests.append(request)
            func answer(_ lead: OrchestratorID, _ model: String? = nil, _ thinking: String? = nil, _ tier: ServiceTier? = nil) -> OrchestratorResult {
                guard let index = summaries.firstIndex(where: { $0.id == lead }) else { return .init() }
                summaries[index].revision += 1
                if let model { (summaries[index].model, summaries[index].thinking, summaries[index].serviceTier) = (model, thinking, tier) }
                return .init(leads: [summaries[index]])
            }
            switch request {
            case .list: return .init(leads: summaries)
            case .read: return .init(leads: summaries)
            case .history: return .init()
            case .message(let lead, _, _, let text):
                if text == "slow" { await withCheckedContinuation { gate = $0 } }
                return answer(lead)
            case .compose(let lead, _, _, _, _, let model, let thinking, let tier): return answer(lead, model, thinking, tier)
            default: return .init()
            }
        }, catalog: listing)
        client.select(a.id)
        await client.refresh()
        requests = []
        let png = NativeImage(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]), name: "screenshot")
        precondition(client.supportsComposer && client.acceptsImages && client.composerModel == opus, "The default model takes images")

        // An image alone, with no pick, is a compose that names no model.
        let imageOnly = await client.send(to: a.id, text: "", images: [png])
        guard case .compose(a.id, _, _, "", let sent, nil, nil, nil)? = requests.last(where: { if case .compose = $0 { true } else { false } }) else {
            preconditionFailure("An image alone is sent as a compose with no model, level or speed")
        }
        precondition(imageOnly && sent.count == 1, "The host accepted the image")

        // Picks wait for the next message; the model without images turns attachments off.
        precondition(client.chooseModel(gpt, thinking: nil) && client.composerModel == gpt && !client.acceptsImages, "A pick shows at once")
        precondition(client.offeredServiceTiers == [.standard, .fast] && client.chooseServiceTier(.fast) && client.composerServiceTier == .fast,
                     "The model offers speed")
        precondition(requests.filter { if case .compose = $0 { true } else { false } }.count == 1, "Choosing sends nothing")
        let refused = await client.send(to: a.id, text: "look", images: [png])
        precondition(!refused, "A model without images is refused before anything is sent")

        // A send for a lead that is not the open one goes nowhere.
        client.select(b.id)
        let before = requests.count
        let stale = await client.send(to: a.id, text: "Atlas words, late", images: [])
        precondition(!stale && requests.count == before, "A late send for another lead sends nothing")
        precondition(client.chooseModel(opus, thinking: nil) && client.composerModel == opus, "A pick belongs to the lead that is open")
        client.select(a.id)
        precondition(client.composerModel == gpt && client.composerServiceTier == .fast, "Atlas kept its picks")

        // The picks go with the next message, which makes them the lead's.
        let faster = await client.send(to: a.id, text: "Use the faster model", images: [])
        guard case .compose(a.id, _, _, "Use the faster model", let none, gpt, nil, .fast)? = requests.last(where: { if case .compose = $0 { true } else { false } }) else {
            preconditionFailure("The next message carries the model and speed")
        }
        precondition(faster && none.isEmpty && client.composerModel == gpt && client.composerServiceTier == .fast, "The lead holds the picks now")

        // A typed stop is never held behind a message still on its way.
        let slow = Task { await client.send(to: a.id, text: "slow", images: []) }
        while gate == nil { await Task.yield() }
        let held = await client.send(to: a.id, text: "another", images: [])
        let stopped = await client.send(to: a.id, text: "stop", images: [])
        precondition(!held && stopped, "A second message waits for the first; a stop goes at once")
        gate?.resume()
        gate = nil
        let first = await slow.value
        precondition(first, "The first message was accepted")

        await checkConversations()
        print("PASS: Orchestrator composer wording, picks, images and stop")
    }

    @MainActor private static func checkConversations() async {
        let lead = OrchestratorSummary(name: "Atlas")
        let first = OrchestratorAssignment(engineerID: .init(), spaceID: .init(), title: "Replay", phase: .running)
        let second = OrchestratorAssignment(engineerID: .init(), spaceID: .init(), title: "Verify", phase: .running)
        let keys = [nil, first.id, second.id].map { OrchestratorComposerPolicy.agent(lead.id, assignment: $0) }
        precondition(Set(keys).count == 3, "Lead and each engineer restore separate positions, even on one host")
        let drafts = [OrchestratorID(), OrchestratorID(), OrchestratorID(), lead.id]
        let rows = OrchestratorDraftRow.rows(drafts, listed: [lead]) { id in
            if id == drafts[0] { return ("  Make a plan ", 0) }
            if id == drafts[1] { return ("", 2) }
            return (id == lead.id ? "already listed" : " ", 0)
        }
        precondition(rows == [.init(id: drafts[0], preview: "Make a plan"), .init(id: drafts[1], preview: "2 images")],
                     "Unsent text and image-only conversations stay reachable after switching; blank or listed leads don't duplicate")

        let cards = [first, second].map { OrchestratorEntry(kind: .progress, text: "Checking", assignmentID: $0.id) }
        let message = OrchestratorEntry(kind: .lead, text: "**Report**\n\n```swift\nlet count = 1\n```")
        let answer = OrchestratorEntry(kind: .engineer, text: "**Reading**", assignmentID: first.id, attemptID: first.attemptID)
        let older = OrchestratorEntry(kind: .person, text: "Start")
        let client = OrchestratorClient { request in
            switch request {
            case .list: return .init(leads: [lead])
            case .read(lead.id):
                return .init(leads: [lead], assignments: [first, second], entries: [cards[0], message, cards[1]], before: cards[0].id)
            case .history(lead.id, nil, cards[0].id): return .init(entries: [older])
            case .history(lead.id, first.id, nil):
                var record = OrchestratorResult(entries: [.init(kind: .instruction, text: "Review")])
                record.stream = .init(lead: lead.id, entry: answer, sequence: 1)
                return record
            default: preconditionFailure("Unexpected host action")
            }
        }
        client.select(lead.id)
        client.inspect(first.id)
        await client.refresh()
        for assignment in [nil, first.id] {
            let store = client.threadStore(for: lead.id, assignmentID: assignment)
            let request = client.threadRequest(for: lead.id, assignmentID: assignment)
            let run = Task { await store.run(request: request) }
            let deadline = ContinuousClock.now + .seconds(5)
            while !store.ready && ContinuousClock.now < deadline { await Task.yield() }
            precondition(store.ready, "Native thread never started")
            guard let row = store.rows.last, let items = row.presentation?.items else { preconditionFailure("Missing native row") }
            if assignment == nil {
                let ids = OrchestratorPresentation.noteEntries(in: row)
                precondition(items.compactMap { ids[$0.id] } == cards.map(\.id), "Matching progress text opens the correct assignment by entry ID")
                guard items.count == 3, case .prose = items[1] else { preconditionFailure("Markdown remains in the native turn between cards") }
                await store.loadOlder()
                precondition(store.rows.first?.id == older.id.uuidString && store.olderCursor == nil, "Native pagination prepends the correct lead page")
            } else {
                precondition(row.live && row.turn.messages.last?.entryID == answer.id.uuidString, "The engineer's live reply is in its own native row")
            }
            run.cancel()
            await run.value
        }
        print("PASS: Orchestrator drafts, conversation keys, native replies and assignment card identity")
    }
}
