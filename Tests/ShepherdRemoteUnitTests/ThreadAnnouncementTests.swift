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

    @Test func aRefusedSendInAFailedThreadSaysNothing() async {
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
        #expect(store.announcement == nil)
    }
}
