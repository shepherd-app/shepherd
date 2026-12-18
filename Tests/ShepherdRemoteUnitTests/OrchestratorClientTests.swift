import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import Testing

/// A scripted host: records each request and answers from `handler`, or holds it until `release`.
@MainActor
private final class FakeOrchestratorHost {
    var requests: [OrchestratorRequest] = []
    var handler: (OrchestratorRequest) throws -> OrchestratorResult = { _ in OrchestratorResult() }
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    var holdWhen: (OrchestratorRequest) -> Bool = { _ in false }

    func transport(_ request: OrchestratorRequest) async throws -> OrchestratorResult {
        requests.append(request)
        let index = requests.count - 1
        if holdWhen(request) { await withCheckedContinuation { held[index] = $0 } }
        return try handler(request)
    }

    func release(_ index: Int) { held.removeValue(forKey: index)?.resume() }

    /// Returns once `count` requests have arrived (no clock: only scheduling).
    func arrived(_ count: Int) async { while requests.count < count { await Task.yield() } }

    var messages: [(operation: UUID, revision: Int, text: String, lead: OrchestratorID)] {
        requests.compactMap {
            if case .message(let lead, let operation, let revision, let text) = $0 { return (operation, revision, text, lead) }
            return nil
        }
    }
}

private func entry(_ text: String, kind: OrchestratorEntry.Kind = .lead, assignment: AssignmentID? = nil) -> OrchestratorEntry {
    OrchestratorEntry(kind: kind, text: text, assignmentID: assignment)
}

@Suite("Orchestrator client") @MainActor
struct OrchestratorClientTests {
    private struct Down: LocalizedError { var errorDescription: String? { "Host unreachable" } }

    private let host: FakeOrchestratorHost
    private let client: OrchestratorClient
    private let lead = OrchestratorSummary(name: "Notifications", revision: 4)
    private let other = OrchestratorSummary(name: "Billing", revision: 1)

    init() {
        let host = FakeOrchestratorHost()
        self.host = host
        client = OrchestratorClient(transport: { try await host.transport($0) })
    }

    @Test func schedulingFencesTheDisplayedQueuePreservesDraftAndRetriesOneOperation() async throws {
        var team = OrchestratorResult(leads: [lead])
        team.schedule = []
        let listed = lead
        host.handler = { request in
            switch request {
            case .list: return .init(leads: [listed])
            case .read: return team
            default: throw Down()
            }
        }
        client.select(lead.id)
        await client.refresh()
        client.draft = "An unrelated instruction"
        #expect(client.supportsScheduler)
        #expect(!(await client.schedule(.dispatch)))
        #expect(client.error == "Host unreachable")
        let replacement = OrchestratorClient(transport: host.transport)
        replacement.restoreSession(from: client)
        team.leads[0].revision += 1
        host.handler = { _ in team }
        #expect(await replacement.schedule(.dispatch))
        let controls = host.requests.filter { if case .schedule = $0 { true } else { false } }
        #expect(controls.count == 2 && controls.first == controls.last)
        guard case .schedule(let target, _, let revision, .dispatch) = controls.first else {
            Issue.record("No scheduling request"); return
        }
        #expect(target == lead.id && revision == lead.revision)
        #expect(replacement.thread?.leads.first?.revision == lead.revision + 1)
        #expect(replacement.draft == "An unrelated instruction" && host.messages.isEmpty)
    }

    @Test func oldHostsNeverReceiveSchedulerCommandsOrChatFallback() async {
        let legacy = OrchestratorResult(leads: [lead])
        host.handler = { _ in legacy }
        client.select(lead.id)
        await client.refresh()
        let before = host.requests
        #expect(!client.supportsScheduler)
        #expect(!(await client.schedule(.dispatch)))
        #expect(host.requests == before)
        #expect(client.error?.contains("Update") == true)
    }

    // MARK: Lead composer

    private var vision: ModelListing {
        .init(models: ["demo/text", "demo/vision"], defaultModel: "demo/text", withoutThinking: ["demo/text"],
              thinkingLevels: ["demo/vision": ["low", "high"]], serviceTiers: ["demo/vision": ["standard", "fast"]],
              withoutImages: ["demo/text"])
    }

    @Test func selectionsAreLocalUntilSendingAndFollowTheLeadAcrossReconnects() async throws {
        let first = OrchestratorClient(transport: host.transport, catalog: vision)
        first.select(lead.id)
        let field = first.composerStore(for: lead.id)
        field.draft = "Review"
        #expect(!first.acceptsImages && !first.chooseThinking("high"))
        #expect(!first.chooseModel("unknown", thinking: nil))
        #expect(first.chooseModel("demo/vision", thinking: nil))
        #expect(!first.chooseThinking("max"))
        #expect(first.chooseThinking("high"))
        #expect(first.chooseServiceTier(.fast))
        first.select(other.id)
        #expect(first.draft.isEmpty && first.composerModel == "demo/text" && first.composerServiceTier == .standard)
        #expect(!first.chooseServiceTier(.fast))
        let stale = await first.send(to: lead.id, text: field.draft, images: [])
        #expect(!stale && host.requests.isEmpty)
        let next = OrchestratorClient(transport: host.transport, catalog: vision)
        next.restoreSession(from: first)
        next.select(lead.id)
        #expect(next.draft == "Review" && next.composerThinking == "high" && next.acceptsImages)
        host.handler = { _ in throw Down() }
        await next.send()
        guard case let .compose(id, _, _, text, images, model, level, tier) = host.requests.first else {
            Issue.record("Expected a lead send with model settings")
            return
        }
        #expect(id == lead.id && text == "Review" && images.isEmpty)
        #expect(model == "demo/vision" && level == "high" && tier == .fast)
        #expect(next.draft == "Review" && next.composerServiceTier == .fast)
        #expect(next.chooseModel("demo/text", thinking: nil))
        #expect(!next.acceptsImages && next.composerThinking == nil && next.composerServiceTier == .standard)
    }

    @Test func imageOnlyRetriesMatchContentAndOptionsWithoutDowngrading() async {
        let client = OrchestratorClient(transport: host.transport, catalog: vision)
        client.select(lead.id)
        let image = NativeImage(mimeType: "image/png", data: Data([3]), name: "Preview.png")
        let rejected = await client.send(to: lead.id, text: "", images: [image])
        #expect(!rejected && host.requests.isEmpty)
        #expect(client.chooseModel("demo/vision", thinking: "low"))
        host.handler = { _ in throw Down() }
        await client.send(to: lead.id, text: "", images: [image])
        await client.send(to: lead.id, text: "", images: [image])
        var changed = image
        changed.data = Data([4])
        await client.send(to: lead.id, text: "", images: [changed])
        #expect(client.chooseThinking("high"))
        await client.send(to: lead.id, text: "", images: [changed])
        let ids: [UUID] = host.requests.compactMap {
            if case let .compose(_, op, _, "", sent, "demo/vision", _, _) = $0, sent.count == 1 { return op }
            return nil
        }
        #expect(ids.count == 4 && ids[0] == ids[1] && Set(ids).count == 3)
        let old = OrchestratorClient(transport: host.transport)
        old.restoreSession(from: client)
        old.draft = "With the selected model"
        await old.send()
        #expect(!old.supportsComposer && host.messages.isEmpty && old.error != nil)
        #expect(old.draft == "With the selected model")
    }

    @Test func stopBypassesAnUnacknowledgedImageAndNeverTakesTheNextDraft() async {
        let client = OrchestratorClient(transport: host.transport, catalog: vision)
        client.select(lead.id)
        #expect(client.chooseModel("demo/vision", thinking: "low"))
        let image = NativeImage(mimeType: "image/png", data: Data([3]))
        host.holdWhen = { if case .compose = $0 { return true }; return false }
        let pending = Task { await client.send(to: lead.id, text: "Check", images: [image]) }
        await host.arrived(1)
        client.draft = "Stop"
        await client.send()
        #expect(host.messages.map(\.text) == ["Stop"])
        client.draft = "Afterwards"
        #expect(client.chooseThinking("high"))
        client.select(other.id)
        host.release(0)
        let accepted = await pending.value
        #expect(accepted && client.draft.isEmpty)
        client.select(lead.id)
        #expect(client.draft == "Afterwards" && client.composerThinking == "high")
    }

    @Test func onlyExactControlsBypassOrOmitTheSelectedModel() async {
        let client = OrchestratorClient(transport: host.transport, catalog: vision)
        let replay = OrchestratorInitiative(title: "Replay")
        let image = NativeImage(mimeType: "image/png", data: Data([3]))
        let prose = "Stop using tabs in the config"
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead], initiatives: [replay]) }
        await client.refresh()
        #expect(client.chooseModel("demo/vision", thinking: "high"))
        host.holdWhen = { if case .compose(_, _, _, "Pending", _, _, _, _) = $0 { return true }; return false }
        let pending = Task { await client.send(to: lead.id, text: "Pending", images: []) }
        await host.arrived(3)
        #expect(await client.send(to: lead.id, text: prose, images: [image]) == false)
        #expect(await client.send(to: lead.id, text: "Stop Replay now", images: []) == false)
        #expect(await client.send(to: lead.id, text: "Resume Replay", images: []) == false)
        #expect(host.requests.count == 3 && client.error == nil)
        for text in ["stop", "Stop the team", "Stop everything", "STOP replay"] {
            #expect(await client.send(to: lead.id, text: text, images: []))
        }
        #expect(host.messages.map(\.text) == ["stop", "Stop the team", "Stop everything", "STOP replay"])
        host.release(2)
        _ = await pending.value
        #expect(await client.send(to: lead.id, text: "Resume Replay", images: []))
        #expect(host.messages.last?.text == "Resume Replay")
        #expect(await client.send(to: lead.id, text: "Stop Replay", images: [image]) == false)
        #expect(client.error?.contains("Remove the attachments") == true)
        for text in [prose, "Resume writing the docs", "Stop Missing"] {
            let index = host.requests.count
            #expect(await client.send(to: lead.id, text: text, images: [image]))
            guard case let .compose(_, _, _, sent, images, model, thinking, _) = host.requests[index] else {
                Issue.record("Ordinary prose lost its attachment or settings"); return
            }
            #expect(sent == text && images == [image] && model == "demo/vision" && thinking == "high")
        }
        #expect(client.error == nil)
    }

    @Test func ambiguousNamesAreNotControlsEvenForReservedAliases() {
        let initiatives = [OrchestratorInitiative(title: "Replay"), .init(title: "REPLAY"), .init(title: "team"), .init(title: "TEAM")]
        for text in ["Stop Replay", "resume replay", "Stop team", "Resume TEAM", "Stop\nReplay", "‘stop’"] {
            #expect(OrchestratorControl(text, initiatives: initiatives) == nil)
        }
        #expect(OrchestratorControl("  Stop Replay  ", initiatives: [initiatives[0]]) == .stop(initiatives[0].id))
        #expect(OrchestratorControl("Resume Team", initiatives: [initiatives[2]]) == .resume(initiatives[2].id))
    }

    // MARK: Routing

    @Test func refreshWithoutSelectionOnlyListsAndANewLeadIsNotReadUntilItExists() async {
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        await client.refresh()
        #expect(host.requests == [.list])
        #expect(client.leads == [lead, other])
        #expect(client.thread == nil)

        client.newLead()
        await client.refresh()
        #expect(host.requests == [.list, .list], "A blank lead has nothing on the host to read")
        #expect(client.selected != nil)
        #expect(client.thread == nil)
        #expect(client.loading == false)
    }

    @Test func blankAndNamedConversationsKeepIndependentDraftsAcrossSelection() throws {
        client.newLead()
        let blank = try #require(client.selected)
        client.draft = "Blank"
        client.select(lead.id)
        #expect(client.draft.isEmpty)
        client.draft = "Ask Mira"
        client.select(lead.id)
        #expect(client.draft == "Ask Mira")
        client.select(other.id)
        #expect(client.draft.isEmpty)
        client.draft = "Another"
        client.select(blank)
        #expect(client.draft == "Blank")
        client.select(other.id)
        #expect(client.draft == "Another")
        client.select(lead.id)
        #expect(client.draft == "Ask Mira")
        #expect(host.requests.isEmpty)
    }

    @Test func selectedLeadReadsAndInspectionReadsOnlyThatAssignmentsHistory() async {
        let assignment = AssignmentID()
        let main = [entry("Why was two seconds rejected?", kind: .person), entry("Rowan found the test")]
        let inner = [entry("Replay took eleven seconds", kind: .evidence, assignment: assignment)]
        host.handler = { request in
            switch request {
            case .list: return OrchestratorResult(leads: [lead, other])
            case .read: return OrchestratorResult(leads: [lead], entries: main)
            case .history: return OrchestratorResult(entries: inner)
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        client.inspect(assignment)
        await client.refresh()
        #expect(host.requests == [.list, .read(lead.id), .history(lead.id, assignmentID: assignment, before: nil)])
        #expect(client.thread?.entries == main)
        #expect(client.inspection?.entries == inner)
        #expect(client.inspecting == assignment)

        client.inspect(nil)
        #expect(client.inspection == nil)
        host.requests = []
        await client.refresh()
        #expect(host.requests == [.list, .read(lead.id)])
    }

    @Test func aFailedRefreshKeepsWhatWasShownAndNamesTheCause() async {
        host.handler = { request in
            if case .list = request { return OrchestratorResult(leads: [lead]) }
            return OrchestratorResult(leads: [lead], entries: [entry("Hello")])
        }
        client.select(lead.id)
        await client.refresh()
        host.handler = { _ in throw Down() }
        await client.refresh()
        #expect(client.error == "Host unreachable")
        #expect(client.thread?.entries.count == 1)
        host.handler = { request in
            if case .list = request { return OrchestratorResult(leads: [lead]) }
            return OrchestratorResult(leads: [lead], entries: [entry("Hello")])
        }
        await client.refresh()
        #expect(client.error == nil)
    }

    @Test func backgroundPollsDoNotFlashLoadingForBlankLeadsOrEmptyInspections() async {
        var loading: [Bool] = []
        host.handler = { [client] _ in
            loading.append(client.loading)
            return OrchestratorResult(leads: [lead])
        }
        client.newLead()
        await client.refresh()
        await client.refresh()
        #expect(loading == [false, false])
        client.select(lead.id)
        client.inspect(AssignmentID())
        loading = []
        await client.refresh()
        #expect(loading == [true, true, true])
        loading = []
        await client.refresh()
        #expect(loading == [false, false, false])
        #expect(!client.loading)
    }

    @Test func sendFailureSurvivesSuccessfulPollsAndPagingUntilExplicitRetryOrSuccessfulSend() async {
        let recent = entry("Newest")
        host.handler = { request in
            if case .message = request { throw Down() }
            return OrchestratorResult(leads: [lead], entries: [recent], before: recent.id)
        }
        client.select(lead.id)
        client.draft = "Keep this draft"
        await client.send()
        await client.refresh()
        await client.earlier(inspection: false)
        #expect(client.error == "Host unreachable")
        client.select(other.id)
        #expect(client.error == nil)
        client.select(lead.id)
        await client.refresh()
        #expect(client.error == "Host unreachable")
        await client.retryRead()
        #expect(client.error == nil && client.draft == "Keep this draft" && host.messages.count == 1)
        await client.send()
        #expect(client.error == "Host unreachable")
        host.handler = { _ in OrchestratorResult(leads: [lead]) }
        await client.send()
        #expect(client.error == nil && client.draft.isEmpty)
        #expect(host.messages.count == 3 && Set(host.messages.map(\.operation)).count == 1)
    }

    // MARK: Selection

    @Test func selectingClearsTheOldThreadAndDropsAnAnswerThatArrivesLate() async {
        host.handler = { request in
            switch request {
            case .list: return OrchestratorResult(leads: [lead, other])
            case .read(let id): return OrchestratorResult(leads: [id == lead.id ? lead : other], entries: [entry(id == lead.id ? "Notifications" : "Billing")])
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        host.holdWhen = { request in if case .read(let id) = request { return id == lead.id }; return false }
        let late = Task { @MainActor in await client.refresh() }
        await host.arrived(2)

        client.select(other.id)
        #expect(client.thread == nil)
        host.holdWhen = { _ in false }
        await client.refresh()
        #expect(client.thread?.entries.map(\.text) == ["Billing"])

        host.release(1)
        await late.value
        #expect(client.selected == other.id)
        #expect(client.thread?.entries.map(\.text) == ["Billing"], "The first lead's reply must not replace the second's thread")
        #expect(client.loading == false)
    }

    @Test func eachLeadKeepsItsOwnDraftAndSelectingAgainChangesNothing() {
        client.select(lead.id)
        client.draft = "half a thought"
        client.select(lead.id)
        #expect(client.draft == "half a thought")
        client.select(other.id)
        #expect(client.draft == "")
        client.draft = "other"
        client.select(lead.id)
        #expect(client.draft == "half a thought")
        client.select(other.id)
        #expect(client.draft == "other")
    }

    @Test func inspectingAClosedOrChangedAssignmentDropsTheOldEvidence() async {
        let first = AssignmentID(), second = AssignmentID()
        host.handler = { request in
            switch request {
            case .list: return OrchestratorResult(leads: [lead])
            case .read: return OrchestratorResult(leads: [lead])
            case .history(_, let assignment, _): return OrchestratorResult(entries: [entry(assignment == first ? "first" : "second")])
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        client.inspect(first)
        await client.refresh()
        #expect(client.inspection?.entries.map(\.text) == ["first"])
        client.inspect(second)
        #expect(client.inspection == nil)
        await client.refresh()
        #expect(client.inspection?.entries.map(\.text) == ["second"])
    }

    // MARK: Earlier pages

    @Test func earlierPagesGoInFrontOfTheThreadAndSurviveARefresh() async {
        let old1 = entry("old 1"), old2 = entry("old 2"), recent1 = entry("recent 1"), recent2 = entry("recent 2")
        let cursorNewest = recent1.id, cursorOlder = old2.id
        host.handler = { request in
            switch request {
            case .list: return OrchestratorResult(leads: [lead])
            case .read: return OrchestratorResult(leads: [lead], entries: [recent1, recent2], before: cursorNewest)
            case .history(_, nil, let before?) where before == cursorNewest:
                return OrchestratorResult(entries: [old1, old2], before: cursorOlder)
            case .history(_, nil, let before?) where before == cursorOlder:
                return OrchestratorResult(entries: [], before: nil)
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        await client.refresh()
        await client.earlier(inspection: false)
        #expect(client.thread?.entries.map(\.text) == ["old 1", "old 2", "recent 1", "recent 2"])
        #expect(client.thread?.before == cursorOlder)

        let fresh = entry("fresh")
        host.handler = { request in
            if case .read = request { return OrchestratorResult(leads: [lead], entries: [recent1, recent2, fresh], before: cursorNewest) }
            return OrchestratorResult(leads: [lead])
        }
        await client.refresh()
        #expect(client.thread?.entries.map(\.text) == ["old 1", "old 2", "recent 1", "recent 2", "fresh"], "Loaded pages stay when the newest page refreshes")
        #expect(client.thread?.before == cursorOlder)

        host.handler = { request in
            if case .history = request { return OrchestratorResult(entries: [], before: nil) }
            return OrchestratorResult(leads: [lead])
        }
        await client.earlier(inspection: false)
        #expect(client.thread?.before == nil)
        let count = host.requests.count
        await client.earlier(inspection: false)
        #expect(host.requests.count == count, "No cursor, no request")
    }

    @Test func aRepeatedOrOverlappingEarlierRequestAddsEachEntryOnce() async {
        let old = entry("old"), recent = entry("recent")
        host.handler = { request in
            switch request {
            case .list: return OrchestratorResult(leads: [lead])
            case .read: return OrchestratorResult(leads: [lead], entries: [recent], before: recent.id)
            case .history: return OrchestratorResult(entries: [old, recent], before: nil)
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        await client.refresh()
        host.holdWhen = { request in if case .history = request { return true }; return false }
        let first = Task { @MainActor in await client.earlier(inspection: false) }
        await host.arrived(3)
        await client.earlier(inspection: false)
        #expect(host.requests.count == 3, "A page already being fetched is not requested twice")
        host.holdWhen = { _ in false }
        host.release(2)
        await first.value
        #expect(client.thread?.entries.map(\.text) == ["old", "recent"])
    }

    @Test func changingInspectionWhilePagingNeverLeavesTheConversationLocked() async {
        let recent = entry("Newest"), old = entry("Earlier"), stale = entry("Stale")
        var page = 0
        host.handler = { request in
            if case .history = request {
                page += 1
                return OrchestratorResult(entries: [page == 1 ? stale : old])
            }
            return OrchestratorResult(leads: [lead], entries: [recent], before: recent.id)
        }
        client.select(lead.id)
        await client.refresh()
        host.holdWhen = { if case .history = $0 { return true }; return false }
        let first = Task { await client.earlier(inspection: false) }
        await host.arrived(3)
        client.inspect(AssignmentID())
        host.release(2)
        await first.value
        #expect(client.thread?.entries == [recent])
        host.holdWhen = { _ in false }
        await client.earlier(inspection: false)
        #expect(client.thread?.entries == [old, recent])
        #expect(client.thread?.before == nil && !client.loading)
    }

    @Test func inspectionHasItsOwnCursorAndAskedForThatAssignment() async {
        let assignment = AssignmentID()
        let a = entry("a", kind: .progress, assignment: assignment), b = entry("b", kind: .evidence, assignment: assignment)
        host.handler = { request in
            switch request {
            case .list, .read: return OrchestratorResult(leads: [lead], before: UUID())
            case .history(_, _, nil): return OrchestratorResult(entries: [b], before: a.id)
            case .history(_, _, a.id?): return OrchestratorResult(entries: [a], before: nil)
            default: return OrchestratorResult()
            }
        }
        client.select(lead.id)
        client.inspect(assignment)
        await client.refresh()
        await client.earlier(inspection: true)
        #expect(host.requests.last == .history(lead.id, assignmentID: assignment, before: a.id))
        #expect(client.inspection?.entries.map(\.text) == ["a", "b"])
        #expect(client.inspection?.before == nil)
        #expect(client.thread?.entries.isEmpty == true)
    }

    // MARK: Sending and retry dedup

    @Test func aNewLeadsFirstSendUsesItsChosenIDAtRevisionZeroAndRetriesReuseTheOperation() async {
        client.newLead()
        let id = client.selected!
        host.handler = { request in
            if case .message = request { throw Down() }
            return OrchestratorResult()
        }
        client.draft = "  Why was the delay rejected?  "
        await client.send()
        #expect(client.error == "Host unreachable")
        #expect(client.draft == "  Why was the delay rejected?  ", "A failed send keeps the draft")

        host.handler = { request in
            if case .list = request { return OrchestratorResult(leads: [OrchestratorSummary(id: id, name: "New", revision: 1)]) }
            return OrchestratorResult(leads: [OrchestratorSummary(id: id, name: "New", revision: 1)])
        }
        await client.send()
        let sent = host.messages
        #expect(sent.count == 2)
        #expect(sent[0].lead == id && sent[1].lead == id)
        #expect(sent[0].revision == 0 && sent[1].revision == 0)
        #expect(sent[0].operation == sent[1].operation, "A retry is the same operation, so the host can deduplicate")
        #expect(sent.map(\.text) == ["Why was the delay rejected?", "Why was the delay rejected?"])
        #expect(client.draft == "")
        #expect(client.error == nil)
        #expect(client.leads.map(\.id) == [id])
        #expect(host.requests.last == .read(id), "Once the lead exists it is read")

        client.draft = "Why was the delay rejected?"
        await client.send()
        #expect(host.messages.last?.operation != sent[0].operation, "An accepted operation is never reused")
        #expect(host.messages.last?.revision == 1)
    }

    @Test func reconnectRestoresInspectedWorkAndPendingOperationAfterLostReply() async {
        let assignment = AssignmentID()
        let line = entry("Replay check", kind: .evidence, assignment: assignment)
        host.handler = { request in
            if case .message = request { throw Down() }
            if case .history = request { return OrchestratorResult(entries: [line]) }
            return OrchestratorResult(leads: [lead])
        }
        client.select(lead.id)
        client.inspect(assignment)
        await client.refresh()
        client.draft = "Try the reconnect case"
        await client.send()
        let next = OrchestratorClient(transport: { try await host.transport($0) })
        next.restoreSession(from: client)
        #expect(next.inspecting == assignment)
        #expect(next.inspection?.entries == [line])
        #expect(next.draft == "Try the reconnect case")
        host.handler = { request in
            if case .history = request { return OrchestratorResult(entries: [line]) }
            return OrchestratorResult(leads: [OrchestratorSummary(id: lead.id, name: "Notifications", revision: 7)])
        }
        await next.refresh()
        await next.send()
        #expect(host.messages.map(\.revision) == [4, 7])
        #expect(host.messages.first?.operation == host.messages.last?.operation)
        #expect(next.draft.isEmpty)
    }

    @Test func editingTheDraftAfterAFailureIsANewOperation() async {
        client.select(lead.id)
        host.handler = { request in
            if case .message = request { throw Down() }
            return OrchestratorResult(leads: [lead])
        }
        client.draft = "first"
        await client.send()
        client.draft = "second"
        await client.send()
        client.draft = "first"
        await client.send()
        let sent = host.messages
        #expect(sent.map(\.text) == ["first", "second", "first"])
        #expect(sent[0].operation == sent[2].operation)
        #expect(sent[0].operation != sent[1].operation)
        #expect(sent.map(\.revision) == [0, lead.revision, lead.revision], "Revision is the one the host last reported")
    }

    @Test func aBlankDraftOrASecondOrdinarySendWhileOneIsPendingSendsNothing() async {
        client.select(lead.id)
        client.draft = "   \n"
        await client.send()
        #expect(host.requests.isEmpty)

        host.handler = { _ in OrchestratorResult(leads: [lead]) }
        host.holdWhen = { request in if case .message = request { return true }; return false }
        client.draft = "Take a look"
        let first = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.draft = "And another thing"
        await client.send()
        #expect(host.messages.map(\.text) == ["Take a look"])
        host.holdWhen = { _ in false }
        host.release(0)
        await first.value
        #expect(client.draft == "And another thing", "Only the accepted text is cleared")
    }

    @Test func stopIsNotHeldBehindABusyLeadsPendingMessage() async {
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead]) }
        host.holdWhen = { request in if case .message(_, _, _, "Keep going") = request { return true }; return false }
        client.draft = "Keep going"
        let pending = Task { @MainActor in await client.send() }
        await host.arrived(1)

        client.draft = "stop"
        await client.send()
        #expect(host.messages.map(\.text) == ["Keep going", "stop"])
        #expect(client.draft == "")

        client.draft = "stop"
        host.holdWhen = { request in if case .message = request { return true }; return false }
        let held = Task { @MainActor in await client.send() }
        await host.arrived(host.requests.count + 1)
        await client.send()
        #expect(host.messages.filter { $0.text == "stop" }.count == 2, "A repeated tap on a stop in flight is not a second stop")
        host.holdWhen = { _ in false }
        host.release(0)
        for index in host.requests.indices { host.release(index) }
        await pending.value
        await held.value
    }

    @Test func aMessageAcceptedForAnotherLeadClearsThatLeadsDraftNotTheNewOnes() async {
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        host.holdWhen = { request in if case .message = request { return true }; return false }
        client.draft = "for the first"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        client.draft = "for the second"
        host.holdWhen = { _ in false }
        host.release(0)
        await send.value
        #expect(client.draft == "for the second")
        client.select(lead.id)
        #expect(client.draft == "")
    }

    // MARK: Drafts while a send is pending (the Mac's model and the phone's host session both select through the client)

    /// Holds the first message until released; `arrived` waits for it.
    private func holdFirstMessage() { host.holdWhen = { [host] request in
        if case .message = request { return host.messages.count == 1 }
        return false
    } }

    @Test func acceptedDraftDoesNotReturnWhenSwitchingAwayAndBackWhileSending() async {
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        holdFirstMessage()
        client.draft = "Start the build"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        client.draft = "Keep this draft"
        host.release(0)
        await send.value
        #expect(client.draft == "Keep this draft", "The open lead's words are not touched by another lead's accepted send")
        client.select(lead.id)
        #expect(client.draft == "", "The accepted message does not come back")
        await client.send()
        #expect(host.messages.count == 1, "There is nothing left to send twice")
        client.select(other.id)
        #expect(client.draft == "Keep this draft")
    }

    @Test func editsMadeWhileAMessageIsPendingSurviveItsAcceptance() async {
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        holdFirstMessage()
        client.draft = "Start the build"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        client.select(lead.id)
        client.draft = "Start the build, then run the tests"
        host.release(0)
        await send.value
        #expect(client.draft == "Start the build, then run the tests")
        client.select(other.id)
        client.select(lead.id)
        #expect(client.draft == "Start the build, then run the tests")
    }

    @Test func aRejectedSendKeepsTheDraftOfALeadLeftWhileSendingAndRetriesTheSameOperation() async {
        client.select(lead.id)
        host.handler = { request in
            if case .message = request { throw Down() }
            return OrchestratorResult(leads: [lead, other])
        }
        holdFirstMessage()
        client.draft = "Start the build"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        host.release(0)
        await send.value
        client.select(lead.id)
        #expect(client.draft == "Start the build")
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        await client.send()
        #expect(host.messages.count == 2 && host.messages[0].operation == host.messages[1].operation)
        #expect(client.draft == "")
    }

    @Test func aReplacementConnectionKeepsEachLeadsDraftAndRetriesTheSameOperation() async {
        client.select(lead.id)
        host.handler = { _ in OrchestratorResult(leads: [lead, other]) }
        holdFirstMessage()
        client.draft = "Start the build"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        client.draft = "Keep this draft"
        let next = OrchestratorClient(transport: { [host] in try await host.transport($0) })
        next.restoreSession(from: client)
        host.release(0)
        await send.value
        #expect(next.draft == "Keep this draft")
        next.select(lead.id)
        #expect(next.draft == "Start the build", "The reply was lost with the old connection, so the words wait for a retry")
        await next.send()
        #expect(host.messages.count == 2 && host.messages[0].operation == host.messages[1].operation)
        #expect(next.draft == "")
        next.select(other.id)
        #expect(next.draft == "Keep this draft")
    }

    @Test func cancellingASendKeepsTheDraftOfALeadLeftWhileSending() async {
        client.select(lead.id)
        host.handler = { request in
            if case .message = request { throw CancellationError() }
            return OrchestratorResult(leads: [lead, other])
        }
        holdFirstMessage()
        client.draft = "Start the build"
        let send = Task { @MainActor in await client.send() }
        await host.arrived(1)
        client.select(other.id)
        host.release(0)
        await send.value
        client.select(lead.id)
        #expect(client.draft == "Start the build")
    }
}
