import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

@Suite("Thread announcements", .timeLimit(.minutes(1)))
@MainActor
struct ThreadAnnouncementTests {
    typealias F = Fixture
    let prompt = F.user("go", id: "u")

    private func question(_ id: String, _ title: String) -> NativeThreadDialog {
        NativeThreadDialog(id: id, kind: .confirm, title: title)
    }

    @Test func aQuestionIsAnnouncedWhenItArrivesNotWhenTheThreadOpensOrIsShownAgain() async {
        let host = FakeHost(F.snapshot(messages: [prompt], dialogs: [question("1", "Continue?")]))
        let store = manualStore()
        var task = await start(store, host)
        #expect(store.announcement == nil, "asked before the thread was opened")

        host.snapshot = F.snapshot(revision: 2, messages: [prompt], dialogs: [question("2", "Delete it?")])
        await store.refresh()
        #expect(store.announcement?.announcement == .question("Delete it?"))
        #expect(store.announcement?.number == 1)

        task.cancel()
        store.suspend()
        host.snapshot = F.snapshot(revision: 3, messages: [prompt], dialogs: [question("3", "Ship it?")])
        task = await start(store, host)
        defer { task.cancel() }
        #expect(store.announcement?.number == 1, "asked while the thread was away")
    }

    @Test(arguments: [(String?.none, ThreadAnnouncement.turnFinished), ("error", ThreadAnnouncement.turnFailed)])
    func aTurnThatEndsIsAnnounced(status: String?, expected: ThreadAnnouncement) async {
        let host = FakeHost(F.snapshot(running: true, messages: [prompt]))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        store.settlePause = { _ in }
        #expect(store.announcement == nil)
        host.snapshot = F.snapshot(revision: 2, messages: [prompt, F.assistant("Done.", status: status, id: "a")])
        await store.refresh()
        await store.settleTask?.value
        #expect(store.announcement?.announcement == expected)
        #expect(store.announcement?.number == 1)
    }

    /// A page that starts mid-reply gives its failed row another identity once the prompt is paged in.
    @Test func pagingInAFailedRepliesPromptSaysNothing() async {
        let failed = F.assistant("529 overloaded", status: "error", id: "e")
        let host = FakeHost(F.snapshot(messages: [failed], olderCursor: "e"))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        #expect(store.lastTurnFailed)
        let row = store.rows.last?.id

        host.next = [.success(.snapshot(value: F.snapshot(messages: [prompt])))]
        await store.loadOlder()
        #expect(store.rows.last?.id != row)
        #expect(store.lastTurnFailed)
        #expect(store.announcement == nil)
    }

    @Test func aRefusedSendInAFailedThreadSaysItWasNotSent() async {
        let failed = F.assistant("529 overloaded", status: "error", id: "e")
        let host = FakeHost(F.snapshot(messages: [prompt, failed]))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        host.action = { _ in .failure(code: "busy", message: "not yet") }
        store.draft = "again"
        await store.send()
        #expect(store.submissions.first?.state == .failed)
        #expect(store.lastTurnFailed)
        #expect(store.announcement?.announcement == .notSent)
        #expect(store.announcement?.number == 1, "said once, and never as a failed turn")
    }

    @Test func aSendWithAnUnknownOutcomeSaysSoOnce() async {
        let host = FakeHost(F.snapshot(messages: [prompt]))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        host.action = { _ in throw RemoteHostClientError.outcomeUnknown(message: "lost") }
        store.draft = "again"
        await store.send()
        #expect(store.announcement?.announcement == .deliveryUnknown)
        #expect(store.announcement?.number == 1)
    }

    @Test func anAcceptedSendSaysNothing() async {
        let host = FakeHost(F.snapshot(messages: [prompt]))
        host.acceptAll()
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        store.draft = "again"
        await store.send()
        #expect(store.sentCount == 1)
        #expect(store.announcement == nil)
    }

    /// Turned away while pi starts, the words are back in the field and go once pi serves.
    @Test func aSendPutBackToWaitForPiSaysNothing() async {
        let host = FakeHost(F.snapshot(messages: [prompt]))
        host.starting = true
        host.refusesSendsWhileStarting = true
        host.acceptAll()
        let store = manualStore()
        store.preview(F.snapshot(session: "s", generation: "preview", messages: [prompt]))
        let task = await start(store, host)
        defer { task.cancel() }
        store.draft = "do the thing"
        let sending = Task { await store.send() }
        await until { store.busy && store.draft == "do the thing" }
        #expect(store.announcement == nil)

        host.starting = false
        await store.refresh()
        await sending.value
        #expect(store.sentCount == 1)
        #expect(store.announcement == nil)
    }
}
