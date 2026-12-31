import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// What dispatched threads sent back, as a client draws it: their own cards, never the person's message.
@Suite("Work report presentation")
struct WorkReportPresentationTests {
    static func report(_ body: String, work: Int = 14, title: String = "Fix folding", status: OrchestratorUpdate.Kind = .finished,
                       clipped: String? = nil) -> NativeWorkReport {
        NativeWorkReport(work: work, title: title, status: status, body: body, threadID: nil, pullRequestNumber: nil, clippedSummary: clipped)
    }

    /// The host's prompt around the reports, with the batch that marks them.
    static func delivery(_ reports: [NativeWorkReport], id: String = "d1") -> NativeThreadMessage {
        var text = "[Shepherd: news of your dispatched work.]"
        let placed = reports.map { report in
            text += "\n\n\(report.workLabel) reported:\n"
            let offset = text.utf8.count
            text += report.body
            return (offset: offset, report: report)
        }
        var message = Fixture.user(text, id: id)
        message.workReportBatch = NativeWorkReportBatch(prompt: text, reports: placed)
        return message
    }

    @Test(arguments: [
        ("Fixed the **fold**.\n\nMore.", "Fixed the fold."),
        ("## What changed\n- one", "What changed"),
        ("```swift\nlet a = 1\n```", "let a = 1"),
        ("---\n\n1 file changed", "1 file changed"),
        ("", ""),
    ])
    func theRowReadsTheFirstWords(body: String, line: String) {
        #expect(Self.report(body).previewLine == line)
    }

    @Test func aClippedReportPreviewsItsOriginalStartAndSaysSo() {
        let report = Self.report("the end of it", clipped: "Rebuilt the parser")
        #expect(report.previewLine == "Rebuilt the parser")
        #expect(report.blocks == [.paragraph("…the end of it")])
        #expect(report.clippedNote(threadIsOpen: true) == "This report was long, so its beginning was left out. The thread has all of it.")
        #expect(report.clippedNote(threadIsOpen: false) == "This report was long, so its beginning was left out.")
        #expect(Self.report("whole").clippedNote(threadIsOpen: true) == nil)
    }

    /// Cut inside a fence, the closing fence would otherwise open one and turn the words after it into code.
    @Test func aReportCutInsideAFenceKeepsItsWordsAsWords() {
        let blocks = Self.report("let b = 2\n```\nAll tests pass.", clipped: "Start").blocks
        #expect(blocks == [.code("…let b = 2", language: nil), .paragraph("All tests pass.")])
    }

    @Test func aReportCutBeforeAListStillShowsItWasCut() {
        #expect(Self.report("- one", clipped: "Start").blocks.first == .paragraph("…"))
    }

    @Test func theCardIsNamedForWhatItHolds() {
        #expect(nativeWorkReportsTitle([Self.report("a")]) == "Report from W14, Fix folding")
        #expect(nativeWorkReportsTitle([Self.report("a"), Self.report("b", work: 15)]) == "2 threads reported back")
    }

    @Test func copyTakesTheReportsWithoutTheHostsFraming() throws {
        let sent = try #require(nativeUserBubbles(Self.delivery([Self.report("one"), Self.report("two", work: 15, title: "Docs")])).first)
        #expect(sent.copyText == "W14 Fix folding\none\n\nW15 Docs\ntwo")
        #expect(try #require(nativeUserBubbles(Fixture.user("hello")).first).copyText == "hello")
    }

    @Test @MainActor func reportsOpenIndependentlyAndCloseBackToTheirClippedHeight() {
        let state = NativeWorkReportExpansion(), a = UUID(), b = UUID()
        state.toggle(a); state.toggle(b); state.showFull(a)
        #expect(state.open == [a, b] && state.full == [a])
        state.toggle(a)
        #expect(state.open == [b] && state.full.isEmpty)
    }

    /// Read mid-turn, a delivery is its cards where the agent read it, and stays in sight when the work folds.
    @Test func aDeliveryReadMidTurnIsNotASteer() {
        let reports = [Self.report("done")]
        let messages = [Fixture.tool("bash", args: #"{"command":"ls"}"#, id: "t1"), Self.delivery(reports), Fixture.assistant("Thanks.", id: "a1")]
        let items = nativeTurnPresentation(messages, live: false).items
        let kinds: [String] = items.map { item in
            switch item {
            case .workReports(_, let found, _): found == reports ? "reports" : "wrong"
            case .steer: "steer"
            case .prose: "prose"
            default: "work"
            }
        }
        #expect(kinds == ["work", "reports", "prose"])
    }

    @Test func aPastedCopyStaysTheirMessage() {
        var pasted = Self.delivery([Self.report("done")])
        pasted.workReportBatch = nil
        let bubbles = nativeUserBubbles(pasted)
        #expect(bubbles.count == 1 && bubbles[0].workReports.isEmpty && bubbles[0].copyText.hasPrefix("[Shepherd:"))
    }

    /// A long report is a closed row until pressed: its words must not size it, or the thread lands in the wrong place.
    @Test func aLongReportCountsAsAClosedRow() {
        let long = String(repeating: "A long line of the report. ", count: 200)
        let user = NativeTurn(id: "t", isUser: true, messages: [Self.delivery([Self.report(long)])]), short = NativeTurn(id: "t", isUser: true, messages: [Self.delivery([Self.report("ok")])])
        #expect(NativeMountedCost.userWords(user) == NativeMountedCost.userWords(short))
    }

    @Test func aThreadsPreviewAttributesTheReports() {
        let preview = ThreadPreview(Fixture.snapshot(messages: [Fixture.user("Fix it"), Self.delivery([Self.report("done")])]))
        #expect(preview.lines.map(\.kind) == [.user, .activity])
        #expect(preview.lines.last?.text == "Report from W14, Fix folding")
    }

    @Test @MainActor func aCopiedTranscriptAttributesTheReports() async throws {
        let page = Fixture.snapshot(messages: [Fixture.user("Fix it", id: "u"), Self.delivery([Self.report("done")])])
        var copied = ""
        #expect(try await ThreadTranscript.copy(fetch: { _ in .snapshot(value: page) }, to: { copied = $0 }))
        #expect(copied == "user: Fix it\n\nreports: W14 Fix folding\ndone")
    }

    /// A delivery waiting behind other messages is still not the person's; words the batch does not prove are.
    @Test func aWaitingDeliveryReadsAsItsReports() {
        let sent = Self.delivery([Self.report("done"), Self.report("ok", work: 15)])
        var waiting = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        waiting.workReportBatch = sent.workReportBatch
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == ["2 threads reported back"])
        waiting.text += " and mine"
        #expect(NativeQueueStack.rows([waiting]).map(\.text) == [waiting.text])
    }

    static func waiting(_ sent: NativeThreadMessage) -> NativeQueuedMessage {
        var item = NativeQueuedMessage(id: UUID(), text: sent.blocks[0].text, sentAt: 0)
        item.workReportBatch = sent.workReportBatch
        return item
    }

    /// Its text is the host's framing: no client offers to edit it, and an edit asked for anyway changes nothing.
    @Test func aWaitingDeliveryIsReadOnlyAndAPersonsMessageIsNot() {
        let item = Self.waiting(Self.delivery([Self.report("done")]))
        // The same words, pasted.
        let pasted = NativeQueuedMessage(id: UUID(), text: item.text, sentAt: 0)
        var queue = [item, pasted]
        #expect(NativeQueueStack.rows(queue).map(\.editable) == [false, true])
        #expect(!NativeQueueRules.edit(item.id, text: "mine", in: &queue) && queue[0] == item)
        #expect(NativeQueueRules.edit(pasted.id, text: "mine", in: &queue) && queue[1].text == "mine")
    }

    /// Steered in, reports stay in the turn that read them; delivered at its end, they open the next one.
    @Test(arguments: [(true, 2), (false, 4)])
    func aSteeredDeliveryDoesNotSplitTheTurn(steered: Bool, turns: Int) {
        var sent = Self.delivery([Self.report("done")])
        if steered { sent.origin = .steered }
        let messages = [Fixture.user("Look"), Fixture.tool("bash", args: #"{"command":"ls"}"#, id: "t1"), sent, Fixture.assistant("Thanks.", id: "a1")]
        #expect(nativeTurns(messages).count == turns)
    }

    // MARK: A refused Continue

    /// A turn the person and the threads opened together, whose reply failed and can't be continued.
    @MainActor private func refused(_ opener: [NativeThreadMessage], during: [NativeThreadMessage] = [], images: [String: Data] = [:],
                                    attached: Bool = false) async throws -> (draft: String, images: [NativeImage], notice: String) {
        var snapshot = Fixture.snapshot(actions: ["send", "images", "checkpointRecovery"],
                                        messages: opener + during + [Fixture.assistant("", status: "error", id: "a")])
        snapshot.checkpointRecovery = NativeCheckpointRecovery(refusal: "recovery_context_changed")
        let host = FakeHost(snapshot), store = NativeThreadStore()
        host.action = { request in
            guard case .image(_, let id, let offset) = request, let data = images[id] else { return .failure(code: NativeImageCode.unknown, message: "gone") }
            return .imageChunk(value: NativeImageChunk(imageID: id, mimeType: "image/png", totalBytes: data.count, offset: offset, data: data))
        }
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        var restored: [NativeImage] = []
        await store.retry(try #require(store.rows.last), composer: .init(isEmpty: { !attached }, attach: { restored += $0 }))
        #expect(!host.actions.contains { if case .send = $0 { true } else { false } }, "nothing is sent")
        return (store.draft, restored, store.notice ?? "")
    }

    private static func picture(_ id: String) -> NativeThreadBlock {
        NativeThreadBlock(kind: .unsupportedImage, text: "[Image]", imageID: id, mimeType: "image/png")
    }

    @Test @MainActor func aMixedFailureRestoresOnlyWhatThePersonSent() async throws {
        let png = NativeThreadImagesTests.image(side: 8)
        var words = Fixture.user("Compare it with this.", id: "u")
        words.blocks.append(Self.picture("shot"))
        var command = Fixture.user("Expanded template", id: "c")
        command.typedCommand = "/check now"
        let sent = [Self.delivery([Self.report("done")]), words, command]
        let result = try await refused(sent, images: ["shot": png])
        #expect(result.draft == "Compare it with this.\n/check now")
        #expect(result.images.map(\.data) == [png] && result.images.first?.mimeType == "image/png")
        #expect(result.notice.hasSuffix("Your message is back in the composer to send again."))
        // An image the host no longer has is said, not dropped quietly.
        let gone = try await refused(sent)
        #expect(gone.images.isEmpty && gone.notice.hasSuffix("Attach its image again."))
        // Never over what the composer holds.
        let busy = try await refused(sent, images: ["shot": png], attached: true)
        #expect(busy.draft.isEmpty && busy.images.isEmpty)
    }

    @Test @MainActor func aFailureThatReportsOpenedRestoresOnlyAPersonsSteer() async throws {
        let reports = Self.delivery([Self.report("done")])
        #expect(try await refused([reports]).draft.isEmpty)
        var steer = Fixture.user("Use the second one", id: "s")
        steer.origin = .steered
        #expect(try await refused([reports], during: [steer]).draft == "Use the second one")
    }

    @Test func anUndoneDeleteIsStillTheReports() {
        let item = Self.waiting(Self.delivery([Self.report("done")]))
        var queue = [item]
        let removed = NativeQueueRules.remove([item.id], from: &queue)
        NativeQueueRules.insert(removed.map(\.item), atQueuedIndex: 0, into: &queue)
        NativeQueueRules.insert(removed.map(\.item), atQueuedIndex: 0, into: &queue)
        #expect(queue.count == 1 && queue[0].workReports.map(\.body) == ["done"])
    }

    /// Queued, handed to the agent, then saved: drawn once at every step, as the same delivery, and open if it was opened.
    @Test @MainActor func aDeliveryIsDrawnOnceFromQueueToHistory() async throws {
        let sent = Self.delivery([Self.report("done"), Self.report("ok", work: 15)], id: "user:1"), item = Self.waiting(sent)
        let batch = try #require(sent.workReportBatch), report = try #require(sent.workReports.first)
        var pending = sent
        pending.entryID = "pending:\(item.id.uuidString)"
        pending.status = "pending"
        pending.operationID = item.id
        var saved = sent
        saved.operationID = item.id
        let host = FakeHost(Fixture.snapshot(running: true, queue: NativeQueue(items: [item], mode: .oneAtATime)))
        let store = NativeThreadStore()
        let run = await start(store, host)
        defer { run.cancel(); store.stop() }
        func delivered() -> [NativeUserBubble] { store.rows.flatMap(\.turn.bubbles) }

        #expect(store.queue.map(\.queueLine) == ["2 threads reported back"] && delivered().isEmpty)
        host.snapshot = Fixture.snapshot(revision: 2, running: true, provisional: [pending], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(store.queue.isEmpty && delivered().map(\.id) == [batch.id.uuidString])
        store.workReports.toggle(report.id)
        host.snapshot = Fixture.snapshot(revision: 3, running: true, messages: [saved], queue: NativeQueue(items: [], mode: .oneAtATime))
        await store.refresh()
        #expect(delivered().map(\.id) == [batch.id.uuidString])
        #expect(delivered().first?.workReports.map(\.id) == sent.workReports.map(\.id) && store.workReports.open == [report.id])
    }

    // MARK: Resolved escalations (W574)

    static let w574Title = "Bound SQLite log growth and compare indexed versus direct search"
    static let w574Missing = "Thread kept: The final reply could not be verified. Inspect the worker thread."

    static func w574Lead(at now: Date) throws -> (OrchestratorLead, AgentID) {
        var lead = OrchestratorLead()
        let space = SpaceID()
        let draft = OrchestratorWork.Draft(title: w574Title, brief: "Compare indexed versus direct search.", kind: .research, spaceID: space)
        let id = try lead.add(draft, at: now)
        let thread = AgentID()
        let claimed = lead.claim(id, thread: thread, branch: nil, at: now)
        #expect(claimed)
        let started = lead.started(id, thread: thread, model: nil)
        #expect(started)
        return (lead, thread)
    }

    static func w574Report(thread: AgentID) -> NativeWorkReport {
        NativeWorkReport(work: 1, title: w574Title, status: .needsYou, body: w574Missing,
                         threadID: thread, pullRequestNumber: nil, clippedSummary: nil)
    }

    /// W574 actual: research done with a retention problem, delivered, read from the file,
    /// then explicitly deleted on the person's cleanup request. No finish/settle ran, so the
    /// detail still names the retention problem and the card stays loud. Done alone never
    /// resolves, and an explicit deletion alone never proves the results came back.
    @Test func w574StaysLoudUntilTheLeadHandlesIt() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        #expect(lead[1]?.state == .done)
        #expect(lead[1]?.detail == Self.w574Missing)
        #expect(lead[1]?.retirementIssue == Self.w574Missing)
        #expect(lead.resolvedThrough[1] == nil)
        let report = Self.w574Report(thread: thread)
        #expect(report.previewLine.contains("Inspect the worker thread"))
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        lead.threadGone(thread, at: t1.addingTimeInterval(10))
        #expect(lead[1]?.threadID == nil)
        #expect(lead[1]?.state == .done)
        #expect(lead[1]?.detail == Self.w574Missing)
        #expect(lead[1]?.retirementIssue == Self.w574Missing)
        #expect(lead.resolvedThrough[1] == nil)
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// W574 acknowledgement: already done with its retention detail, thread already deleted.
    /// An explicit finish (settle done with the recovery note) records handling; the saved
    /// card goes quiet and stays quiet, while the retention issue and the report's words
    /// are unchanged. This is the precise path to acknowledge the real W574.
    @Test func w574QuietsOnceHandledAndStaysQuiet() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        let report = Self.w574Report(thread: thread)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        lead.threadGone(thread, at: t1.addingTimeInterval(10))
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        try lead.settle(1, .done, note: "Recovered benchmarks from worker file; final reply stays unverified.", at: t2)
        #expect(lead[1]?.threadID == nil)
        #expect(lead[1]?.retirementIssue == Self.w574Missing)
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        #expect(report.body == Self.w574Missing)
    }

    /// Ordinary returns, waiting work and live escalations never read as resolved.
    @Test func unresolvedControlsStayLoud() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        let finished = NativeWorkReport(work: 1, title: Self.w574Title, status: .finished, body: "All benchmarks ran.",
                                        threadID: thread, pullRequestNumber: nil, clippedSummary: nil)
        #expect(!nativeWorkReportIsResolved(finished, sentAt: deliveredAt, in: lead))
        #expect(!nativeWorkReportIsResolved(Self.w574Report(thread: thread), sentAt: nil, in: lead))
        #expect(!nativeWorkReportIsResolved(Self.w574Report(thread: thread), sentAt: deliveredAt, in: nil))
        var failedLead = OrchestratorLead()
        let space = SpaceID()
        let draft = OrchestratorWork.Draft(title: "Ship it", brief: "Do it", kind: .change, spaceID: space)
        let id = try failedLead.add(draft, at: t0)
        let worker = AgentID()
        let failedClaimed = failedLead.claim(id, thread: worker, branch: "work", at: t0)
        #expect(failedClaimed)
        let failedStarted = failedLead.started(id, thread: worker, model: nil)
        #expect(failedStarted)
        failedLead.turnFailed(worker, "The provider was overloaded.", at: t1)
        let failed = NativeWorkReport(work: id, title: "Ship it", status: .failed, body: "The provider was overloaded.",
                                      threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
        #expect(!nativeWorkReportIsResolved(failed, sentAt: deliveredAt, in: failedLead))
        var quietLead = OrchestratorLead()
        let qid = try quietLead.add(draft, at: t0)
        let qworker = AgentID()
        let quietClaimed = quietLead.claim(qid, thread: qworker, branch: "work", at: t0)
        #expect(quietClaimed)
        let quietStarted = quietLead.started(qid, thread: qworker, model: nil)
        #expect(quietStarted)
        quietLead.quiet(qworker, minutes: 21, at: t1)
        let quiet = NativeWorkReport(work: qid, title: "Ship it", status: .quiet, body: "No activity for 21 minutes.",
                                     threadID: qworker, pullRequestNumber: nil, clippedSummary: nil)
        #expect(!nativeWorkReportIsResolved(quiet, sentAt: deliveredAt, in: quietLead))
    }

    /// A newer escalation stays loud while the handled one stays quiet; handling never
    /// quiets a delivery that came after it.
    @Test func repeatedEscalationKeepsOnlyTheNewestLoud() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        let t3 = t0.addingTimeInterval(180)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let firstEnded = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(firstEnded)
        let first = Self.w574Report(thread: thread)
        let firstAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        try lead.settle(1, .done, note: "Recovered: indexed 8ms, direct 41ms.", at: t2)
        #expect(nativeWorkReportIsResolved(first, sentAt: firstAt, in: lead))
        try lead.resumed(1, at: t2.addingTimeInterval(5))
        lead.needsPerson(thread, "Which retention window should I keep?", tellLead: true, at: t3)
        let second = NativeWorkReport(work: 1, title: Self.w574Title, status: .needsYou, body: "Which retention window should I keep?",
                                      threadID: thread, pullRequestNumber: nil, clippedSummary: nil)
        let secondAt = t3.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(nativeWorkReportIsResolved(first, sentAt: firstAt, in: lead))
        #expect(!nativeWorkReportIsResolved(second, sentAt: secondAt, in: lead))
    }

    /// The quiet state survives a restart: the persisted lead decodes with its handling
    /// index, and the saved card resolves the same from the restored delivery time.
    @Test func resolutionReplaysAfterRestart() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let replayEnded = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(replayEnded)
        let report = Self.w574Report(thread: thread)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        try lead.settle(1, .done, note: "Recovered: indexed 8ms, direct 41ms.", at: t2)
        lead.threadGone(thread, at: t2.addingTimeInterval(5))
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: restored))
        #expect(restored.resolvedThrough[1] == lead.resolvedThrough[1])
        let legacy = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(OrchestratorLead()))
        #expect(legacy.resolvedThrough.isEmpty)
    }

    /// Explicitly clearing settled history quiets its cards; a merely missing record never does.
    @Test func clearedHistoryQuietsWhileAMissingRecordDoesNot() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        let t3 = t0.addingTimeInterval(180)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let clearedEnded = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(clearedEnded)
        try lead.settle(1, .done, note: "Landed.", at: t2)
        let cleared = lead.clearPastWork(at: t3)
        #expect(cleared == 1)
        #expect(lead[1] == nil)
        let report = Self.w574Report(thread: thread)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        let trimmed = OrchestratorLead()
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: trimmed))
    }

    /// Clearing after the thread was already deleted still quiets: the explicit clear
    /// records handling even though no thread remains to name.
    @Test func clearingAfterDeletionQuietsWithoutAThread() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t3 = t0.addingTimeInterval(180)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        lead.updates.removeAll()
        lead.threadGone(thread, at: t1.addingTimeInterval(10))
        let report = Self.w574Report(thread: thread)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        let cleared = lead.clearPastWork(at: t3)
        #expect(cleared == 1)
        #expect(lead[1] == nil)
        #expect(lead.clearedThreads.isEmpty)
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// Unrelated movement never hides an outstanding unverified report: a branch rename
    /// for the same work, or settling another piece of work, leaves the card loud.
    /// The fenced body also pins the fallback to the stored detail, not the preview line.
    @Test func unrelatedUpdatesCannotHideAnOutstandingReport() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var lead = OrchestratorLead()
        let space = SpaceID()
        let draft = OrchestratorWork.Draft(title: "Ship it", brief: "Do it", kind: .change, spaceID: space)
        let id = try lead.add(draft, at: t0)
        let worker = AgentID()
        let claimed = lead.claim(id, thread: worker, branch: "work", at: t0)
        #expect(claimed)
        let started = lead.started(id, thread: worker, model: nil)
        #expect(started)
        let body = "```\nWhich retention window should I keep?\n```"
        lead.needsPerson(worker, body, tellLead: true, at: t1)
        let report = NativeWorkReport(work: id, title: "Ship it", status: .needsYou, body: body,
                                      threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
        #expect(report.previewLine != OrchestratorWork.firstLine(body))
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        lead.reconcileBranch(worker, to: "work-renamed", at: t2)
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        let other = OrchestratorWork.Draft(title: "Other", brief: "Other", kind: .research, spaceID: space)
        let otherID = try lead.add(other, at: t2)
        let otherThread = AgentID()
        let otherClaimed = lead.claim(otherID, thread: otherThread, branch: nil, at: t2)
        #expect(otherClaimed)
        let otherStarted = lead.started(otherID, thread: otherThread, model: nil)
        #expect(otherStarted)
        let otherEnded = lead.turnEnded(otherThread, text: "Other results.", pullRequest: nil, at: t2.addingTimeInterval(5))
        #expect(otherEnded)
        try lead.settle(otherID, .done, note: "Other landed.", at: t2.addingTimeInterval(10))
        #expect(lead.resolvedThrough[otherID] != nil)
        #expect(lead.resolvedThrough[id] == nil)
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// Pre-upgrade handling without the index still quiets through the work's own
    /// movement: resumed past the delivery with its detail changed.
    @Test func preUpgradeHandlingFallsBackToWorkMovement() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var (lead, thread) = try Self.w574Lead(at: t0)
        let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        let report = Self.w574Report(thread: thread)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        try lead.resumed(1, at: t2)
        lead.resolvedThrough.removeValue(forKey: 1)
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// An acknowledgement survives the automatic trim: the row goes but handling stays,
    /// so the saved card never goes loud again.
    @Test func acknowledgementSurvivesTrim() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var lead = OrchestratorLead()
        let space = SpaceID()
        var firstThread = AgentID()
        for n in 1...61 {
            let draft = OrchestratorWork.Draft(title: "Research \(n)", brief: "Go", kind: .research, spaceID: space)
            let id = try lead.add(draft, at: t0.addingTimeInterval(Double(n)))
            let thread = AgentID()
            if n == 1 { firstThread = thread }
            let claimed = lead.claim(id, thread: thread, branch: nil, at: t0.addingTimeInterval(Double(n)))
            #expect(claimed)
            let started = lead.started(id, thread: thread, model: nil)
            #expect(started)
            if n == 1 {
                let ended = lead.turnEnded(thread, text: nil, pullRequest: nil, at: t0.addingTimeInterval(120))
                #expect(ended)
            } else {
                let ended = lead.turnEnded(thread, text: "Results \(n).", pullRequest: nil, at: t0.addingTimeInterval(Double(n)))
                #expect(ended)
            }
            lead.threadGone(thread, at: t0.addingTimeInterval(Double(n) + 5))
        }
        let report = NativeWorkReport(work: 1, title: "Research 1", status: .needsYou, body: Self.w574Missing,
                                      threadID: firstThread, pullRequestNumber: nil, clippedSummary: nil)
        let deliveredAt = t0.addingTimeInterval(125).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        try lead.settle(1, .done, note: "Acknowledged after trim pressure.", at: t0.addingTimeInterval(300))
        #expect(lead[1] == nil)
        #expect(lead.resolvedThrough[1] != nil)
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// F1: deleting open work stops it with a changed detail, but that absence never
    /// handles a prior needs-you, failed or stuck card. All three stay loud.
    @Test func openDeletionNeverResolvesItsEscalations() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        let space = SpaceID()
        for status in [OrchestratorUpdate.Kind.needsYou, .failed, .quiet] {
            var lead = OrchestratorLead()
            let draft = OrchestratorWork.Draft(title: "Ship \(status)", brief: "Go", kind: .change, spaceID: space)
            let id = try lead.add(draft, at: t0)
            let worker = AgentID()
            let claimed = lead.claim(id, thread: worker, branch: "work", at: t0)
            #expect(claimed)
            let started = lead.started(id, thread: worker, model: nil)
            #expect(started)
            let body: String
            switch status {
            case .needsYou:
                body = "Which retention window should I keep?"
                lead.needsPerson(worker, body, tellLead: true, at: t1)
            case .failed:
                body = "The provider was overloaded."
                lead.turnFailed(worker, body, at: t1)
            case .quiet:
                body = "No activity for 21 minutes."
                lead.quiet(worker, minutes: 21, at: t1)
            case .finished: body = "unreachable"
            }
            let report = NativeWorkReport(work: id, title: "Ship \(status)", status: status, body: body,
                                          threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
            let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
            #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
            lead.threadGone(worker, at: t2)
            #expect(lead[id]?.state == .stopped)
            #expect(lead[id]?.detail == OrchestratorWork.deletedDetail)
            #expect(lead.resolvedThrough[id] == nil)
            #expect(!nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
        }
    }

    /// F2: an invalidation rewrites the row and tells a new failure, but it never handles
    /// the prior escalation. The previous card and the new failed card both stay loud.
    @Test func invalidationKeepsPreviousAndNewerAlertsLoud() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var lead = OrchestratorLead()
        let space = SpaceID()
        let draft = OrchestratorWork.Draft(title: "Ship it", brief: "Go", kind: .change, spaceID: space)
        let id = try lead.add(draft, at: t0)
        let worker = AgentID()
        let claimed = lead.claim(id, thread: worker, branch: "work", at: t0)
        #expect(claimed)
        let started = lead.started(id, thread: worker, model: nil)
        #expect(started)
        let priorBody = "Which retention window should I keep?"
        lead.needsPerson(worker, priorBody, tellLead: true, at: t1)
        let prior = NativeWorkReport(work: id, title: "Ship it", status: .needsYou, body: priorBody,
                                     threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
        let priorAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(prior, sentAt: priorAt, in: lead))
        lead.commitVerified(worker, commit: String(repeating: "a", count: 40))
        lead.invalidateCommit(worker, at: t2)
        #expect(lead[id]?.detail == OrchestratorWork.invalidatedDetail)
        #expect(lead.resolvedThrough[id] == nil)
        #expect(!nativeWorkReportIsResolved(prior, sentAt: priorAt, in: lead))
        let newer = NativeWorkReport(work: id, title: "Ship it", status: .failed,
                                     body: "W\(id) no longer has its verified commit on its branch.",
                                     threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
        let newerAt = t2.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(!nativeWorkReportIsResolved(newer, sentAt: newerAt, in: lead))
    }

    /// Actual W574 shape, without new fields and without pinning the ID or note: done
    /// with an old-host finish note, the original retention issue still present, thread
    /// already deleted. The legacy fallback still reads the deliberate acknowledgement.
    @Test func w574DoneShapeResolvesWithoutNewFields() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(60)
        let t2 = t0.addingTimeInterval(120)
        var lead = OrchestratorLead()
        let space = SpaceID()
        let draft = OrchestratorWork.Draft(title: Self.w574Title, brief: "Compare indexed versus direct search.",
                                           kind: .research, spaceID: space)
        let id = try lead.add(draft, at: t0)
        let worker = AgentID()
        let claimed = lead.claim(id, thread: worker, branch: nil, at: t0)
        #expect(claimed)
        let started = lead.started(id, thread: worker, model: nil)
        #expect(started)
        let ended = lead.turnEnded(worker, text: nil, pullRequest: nil, at: t1)
        #expect(ended)
        lead.threadGone(worker, at: t1.addingTimeInterval(10))
        let note = "Recovered results from output file. All checks preserved. Final reply remains unverified."
        try lead.settle(id, .done, note: note, at: t2)
        #expect(lead[id]?.state == .done)
        #expect(lead[id]?.threadID == nil)
        #expect(lead[id]?.retirementIssue == Self.w574Missing)
        lead.resolvedThrough.removeValue(forKey: id)
        let report = NativeWorkReport(work: id, title: Self.w574Title, status: .needsYou, body: Self.w574Missing,
                                      threadID: worker, pullRequestNumber: nil, clippedSummary: nil)
        let deliveredAt = t1.addingTimeInterval(5).timeIntervalSince1970 * 1000
        #expect(nativeWorkReportIsResolved(report, sentAt: deliveredAt, in: lead))
    }

    /// F3: handling is bounded to the newest entries. Eviction never hides a pending
    /// issue; at worst a very old handled card goes loud again.
    @Test func handlingIndexIsBoundedAndEvictionNeverHidesPending() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var lead = OrchestratorLead()
        let space = SpaceID()
        let limit = OrchestratorLead.resolvedThroughLimit
        #expect(limit == 200)
        let firstDraft = OrchestratorWork.Draft(title: "Work 1", brief: "Go", kind: .research, spaceID: space)
        let firstID = try lead.add(firstDraft, at: t0)
        let firstThread = AgentID()
        let firstClaimed = lead.claim(firstID, thread: firstThread, branch: nil, at: t0)
        #expect(firstClaimed)
        let firstStarted = lead.started(firstID, thread: firstThread, model: nil)
        #expect(firstStarted)
        let firstEnded = lead.turnEnded(firstThread, text: nil, pullRequest: nil, at: t0.addingTimeInterval(60))
        #expect(firstEnded)
        try lead.settle(firstID, .done, note: "First handled.", at: t0.addingTimeInterval(120))
        for n in 2...(limit + 20) {
            let draft = OrchestratorWork.Draft(title: "Work \(n)", brief: "Go", kind: .research, spaceID: space)
            let at = t0.addingTimeInterval(1_000 + Double(n))
            let id = try lead.add(draft, at: at)
            let thread = AgentID()
            let claimed = lead.claim(id, thread: thread, branch: nil, at: at)
            #expect(claimed)
            let started = lead.started(id, thread: thread, model: nil)
            #expect(started)
            let ended = lead.turnEnded(thread, text: "Results \(n).", pullRequest: nil, at: at)
            #expect(ended)
        }
        #expect(lead.resolvedThrough.count <= limit)
        #expect(lead.resolvedThrough[firstID] == nil)
        let newestID = limit + 20
        #expect(lead.resolvedThrough[newestID] != nil)
        let pendingBody = "Which window should stay?"
        let pendingReport = NativeWorkReport(work: newestID, title: "Work \(newestID)", status: .needsYou, body: pendingBody,
                                             threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let handledAt = lead.resolvedThrough[newestID]?.timeIntervalSince1970 ?? 0
        let pendingAt = (handledAt * 1000) + 5_000
        #expect(!nativeWorkReportIsResolved(pendingReport, sentAt: pendingAt, in: lead))
    }

    /// F3 replay: the bound survives a restart, keeping the newest handling.
    @Test func boundedHandlingReplaysAfterRestart() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var lead = OrchestratorLead()
        let space = SpaceID()
        let limit = OrchestratorLead.resolvedThroughLimit
        for n in 1...(limit + 10) {
            let draft = OrchestratorWork.Draft(title: "Work \(n)", brief: "Go", kind: .research, spaceID: space)
            let at = t0.addingTimeInterval(Double(n))
            let id = try lead.add(draft, at: at)
            let thread = AgentID()
            let claimed = lead.claim(id, thread: thread, branch: nil, at: at)
            #expect(claimed)
            let started = lead.started(id, thread: thread, model: nil)
            #expect(started)
            let ended = lead.turnEnded(thread, text: "Results \(n).", pullRequest: nil, at: at)
            #expect(ended)
        }
        #expect(lead.resolvedThrough.count <= limit)
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored.resolvedThrough.count <= limit)
        #expect(restored.resolvedThrough == lead.resolvedThrough)
        let newestID = limit + 10
        #expect(restored.resolvedThrough[newestID] != nil)
        #expect(restored.resolvedThrough[1] == nil)
    }
}
