import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A host whose working tree moves in three stages: a turn running, the turn settled (a hunk above shifts every line's id, not
/// its number), then a change made with no turn (the commented line is gone). Drives the real screens and checks what they show.
@MainActor enum ReviewFollowFixture {
    final class Stage: @unchecked Sendable {
        private let lock = NSLock()
        private var stage = 0
        var value: Int {
            get { lock.withLock { stage } }
            set { lock.withLock { stage = newValue } }
        }
    }

    nonisolated(unsafe) static let stage = Stage()
    nonisolated static let ledger = "Sources/Ledger.swift"
    nonisolated static let refund = "Sources/Refund.swift"

    /// Fails the next request for a whole file, as a host that dropped out would.
    nonisolated static let failsWhole = Stage()
    /// The turn whose changed files the thread's card opens: it changed the refund alone.
    nonisolated static let turn = UUID()

    nonisolated static func files(_ stage: Int) -> [DiffFile] {
        let top = stage > 0 ? "@@ -1,3 +1,3 @@\n import Foundation\n-import Ledger\n+import Payments\n \n" : ""
        let total = stage > 1 ? "+    let total = rows.sum()" : "+    let total = rows.total"
        return DiffFile.parse("""
        diff --git a/\(ledger) b/\(ledger)
        --- a/\(ledger)
        +++ b/\(ledger)
        \(top)@@ -40,3 +40,3 @@ func balance() {
             let rows = load()
        -    let total = 0
        \(total)
             return total
        diff --git a/\(refund) b/\(refund)
        new file mode 100644
        --- /dev/null
        +++ b/\(refund)
        @@ -0,0 +1,30 @@
        \((1...30).map { "+let refund\($0) = stage\(stage)" }.joined(separator: "\n"))
        """ + "\n")
    }

    static func hosts() -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        let stage = stage
        let changes = (0...2).map {
            ChangesFixture.reply(ChangesFixture.Repo(files: files($0), branch: "agent/refunds", base: "main", baseName: "main",
                                                     mergeBase: "3f2a91c", lastTurn: nil, turnFiles: []))
        }
        let snapshots = [ChangesTurn.State.running, .ready, .ready].map { FixtureData.thread(turn: FixtureData.previewTurn(state: $0)) }
        hosts[0].reply = { request in
            let now = stage.value
            if case .nativeThread(let id, let agent, .snapshot) = request, agent == FixtureData.preview {
                var snapshot = snapshots[now]
                snapshot.revision = UInt64(now + 1)
                return .nativeThread(id: id, result: .snapshot(value: snapshot))
            }
            if case .agentQuery(let id, _, .changesFile(_, _, _, let options, _)) = request, options.fullFiles, failsWhole.value > 0 {
                failsWhole.value = 0
                return .error(id: id, code: ChangesError.gitFailed, message: "git stopped")
            }
            guard let reply = changes[now](request) else { return nil }
            if case .agentResult(let id, .changesList(var list)) = reply {
                list.revision = ChangesRevision(old: "3f2a91c0d4", new: "stage\(now)")
                if list.scope == .turn(id: turn) {
                    list.files = files(now).filter { $0.id == refund }.map(ChangesFile.init(listing:))
                    list.revision.old = "turn"
                }
                return .agentResult(id: id, result: .changesList(list))
            }
            return reply
        }
        return hosts
    }

    private static func check(_ ok: Bool, _ what: String) {
        FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)")
    }

    private static func text(_ store: ReviewStore, _ lineID: Int?) -> String? {
        store.diff(ledger)?.hunks.flatMap(\.lines).first { $0.id == lineID }?.text
    }

    static func run(_ app: MobileApp) async {
        let ref = FixtureData.ref(FixtureData.preview)
        let store = ReviewStores.shared.store(for: ref)
        await ReviewFixture.loaded(store)
        await ChangesFixture.filesLoaded(store)
        let lines = store.diff(ledger)?.hunks.flatMap(\.lines) ?? []
        guard let total = lines.first(where: { $0.text.contains("rows.total") }), let load = lines.first(where: { $0.text.contains("load()") })
        else { check(false, "the first diff is in"); return }
        store.select(fileID: ledger, lineID: total.id)
        store.draft = "Cache this."
        store.saveDraft()
        store.select(fileID: ledger, lineID: load.id)
        store.draft = "Half a thou"
        store.toggleViewed(refund)

        // The turn settles with the review on screen: it reloads by itself, never empty meanwhile.
        var emptied = false
        stage.value = 1
        await FixtureWindows.wait("the settled turn's diff", seconds: 60) {
            emptied = emptied || store.diff(ledger) == nil || store.entries.isEmpty
            return store.list?.revision.new == "stage1" && !store.loading
        }
        check(!emptied, "a settled turn reloads the review on screen without emptying it")
        check(store.comments.count == 1 && store.comments[0].lineID != total.id && text(store, store.comments[0].lineID) == total.text,
              "the comment moved with its line")
        check(store.selection?.lineID != load.id && text(store, store.selection?.lineID) == load.text && store.draft == "Half a thou",
              "the half-typed comment moved with its line")
        check(store.viewed == [refund], "the viewed mark stays")

        // Away: the files change with no turn. Opening a changed file from the thread shows them.
        // Half open (iPhone Duo) the review is pushed over the thread too, on the split view's stack.
        let navigator = app.navigator
        if navigator.layout == .phone { navigator[path: navigator.tab].removeLast() }
        else if navigator.padFolded { navigator.padPath.removeLast() } else { navigator.sidePane.isOpen = false }
        await FixtureWindows.wait("the review left the screen", seconds: 20) { store.viewers == 0 }
        stage.value = 2
        ReviewHooks.open(thread: ref, file: refund, navigator: navigator)
        await FixtureWindows.wait("the diff as it is now", seconds: 60) { store.list?.revision.new == "stage2" && !store.loading }
        if navigator.layout == .phone || navigator.padFolded {
            let path = navigator.layout == .phone ? navigator[path: navigator.tab] : navigator.padPath
            check(Array(path.suffix(2)) == [.review(.changes(ref, file: nil)), .review(.diff(ref, path: refund))],
                  "a changed file in the thread opens its diff, over the list of files")
        } else {
            check(navigator.sidePane.isOpen && store.currentFile == refund, "a changed file in the thread opens in the side pane")
        }
        await ReviewFixture.until { store.diff(refund)?.hunks.first?.lines.first?.text.contains("stage2") == true && store.texts[refund] != nil }
        let shown = store.unifiedRows(refund, gaps: false)
        check(shown.count == 31, "every added line shows, none folded (\(shown.count) rows)")
        store.ensure(ledger)
        await ReviewFixture.until { store.diff(ledger)?.hunks.flatMap(\.lines).contains { $0.text.contains("sum()") } == true }
        check(store.comments.count == 1 && text(store, store.comments[0].lineID) == nil && store.comments[0].content == total.text,
              "a comment whose line is gone sits under no other line and still quotes its own")
        check(store.detachedComments(ledger).map(\.id) == store.comments.map(\.id), "and is still listed")
        store.select(fileID: ledger, lineID: store.comments[0].lineID)
        store.draft = "Cache the sum."
        store.saveDraft()
        check(store.comments.map(\.text) == ["Cache the sum."] && store.comments[0].content == total.text, "and still edited")

        // A gap whose lines could not be read says so, and opens on the next tap.
        failsWhole.value = 1
        store.loadWhole(ledger)
        await ReviewFixture.until { store.copyNotice != nil }
        check(store.copyNotice?.contains("git stopped") == true && store.diff(ledger) != nil, "a gap that failed to open says why and keeps the diff")
        store.copyNotice = nil
        store.loadWhole(ledger)
        await FixtureWindows.wait("the gap asks again", seconds: 10) { store.isWhole(ledger) }
        check(store.copyNotice == nil, "and opens when tapped again")

        // With the review on screen, a changed file in a turn's card opens that turn.
        ReviewHooks.open(thread: ref, turn: turn, file: refund, navigator: navigator)
        await FixtureWindows.wait("the turn's diff", seconds: 60) { store.list?.scope == .turn(id: turn) && !store.loading }
        check(store.currentFile == refund, "a turn's changed file opens while Changes is on screen")
        check(store.entries.map(\.id) == [refund] && store.unlistedComments.map(\.id) == store.comments.map(\.id) && store.comments.count == 1,
              "a comment on a file this scope leaves out is still listed")
        print("REVIEW FOLLOW CHECK COMPLETE")
    }
}
