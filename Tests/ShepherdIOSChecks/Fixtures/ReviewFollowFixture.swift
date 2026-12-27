import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import UIKit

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
    /// Refuses every list while set, as a host that dropped out would: a phone's tap asks twice, for the review behind and the diff
    /// screen over it. `refused` counts them.
    nonisolated static let failsList = Stage()
    nonisolated static let refused = Stage()
    /// The turn whose changed files the thread's card opens, and another whose one file's path only ends the same.
    nonisolated static let turn = UUID()
    nonisolated static let rootTurn = UUID()
    nonisolated static let turnFiles = [turn: ["Sources/Audit.swift", refund], rootTurn: ["Refund.swift"]]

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
            if case .agentQuery(let id, _, .changesList) = request, failsList.value > 0 {
                refused.value += 1
                return .error(id: id, code: ChangesError.gitFailed, message: "git stopped")
            }
            guard let reply = changes[now](request) else { return nil }
            if case .agentResult(let id, .changesList(var list)) = reply {
                list.revision = ChangesRevision(old: "3f2a91c0d4", new: "stage\(now)")
                if case .turn(let id) = list.scope, let paths = turnFiles[id] {
                    list.files = paths.map { path in
                        ChangesFile(listing: DiffFile.parse("diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n@@ -1 +1 @@\n-old\n+new\n")[0])
                    }
                    list.revision.old = id.uuidString
                }
                return .agentResult(id: id, result: .changesList(list))
            }
            return reply
        }
        // It takes the review's message, as a host does; nothing else that would change it.
        hosts[0].accepts = { request in
            guard case .nativeThread(let id, _, let command) = request, case .send = command else { return nil }
            return .nativeThread(id: id, result: .accepted(operationID: UUID()))
        }
        return hosts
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
        else { FixtureCheck.check(false, "the first diff is in"); return }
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
        FixtureCheck.check(!emptied, "a settled turn reloads the review on screen without emptying it")
        FixtureCheck.check(store.comments.count == 1 && store.comments[0].lineID != total.id && text(store, store.comments[0].lineID) == total.text,
              "the comment moved with its line")
        FixtureCheck.check(store.selection?.lineID != load.id && text(store, store.selection?.lineID) == load.text && store.draft == "Half a thou",
              "the half-typed comment moved with its line")
        FixtureCheck.check(store.viewed == [refund], "the viewed mark stays")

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
            FixtureCheck.check(Array(path.suffix(2)) == [.review(.changes(ref, file: nil)), .review(.diff(ref, path: refund))],
                  "a changed file in the thread opens its diff, over the list of files")
        } else {
            FixtureCheck.check(navigator.sidePane.isOpen && store.currentFile == refund, "a changed file in the thread opens in the side pane")
        }
        await ReviewFixture.until { store.diff(refund)?.hunks.first?.lines.first?.text.contains("stage2") == true && store.texts[refund] != nil }
        let shown = store.unifiedRows(refund, gaps: false)
        FixtureCheck.check(shown.count == 31, "every added line shows, none folded (\(shown.count) rows)")
        store.ensure(ledger)
        await ReviewFixture.until { store.diff(ledger)?.hunks.flatMap(\.lines).contains { $0.text.contains("sum()") } == true }
        FixtureCheck.check(store.comments.count == 1 && text(store, store.comments[0].lineID) == nil && store.comments[0].content == total.text,
              "a comment whose line is gone sits under no other line and still quotes its own")
        FixtureCheck.check(store.detachedComments(ledger).map(\.id) == store.comments.map(\.id), "and is still listed")
        store.select(fileID: ledger, lineID: store.comments[0].lineID)
        store.draft = "Cache the sum."
        store.saveDraft()
        FixtureCheck.check(store.comments.map(\.text) == ["Cache the sum."] && store.comments[0].content == total.text, "and still edited")

        // A gap whose lines could not be read says so, and opens on the next tap.
        failsWhole.value = 1
        store.loadWhole(ledger)
        await ReviewFixture.until { store.copyNotice != nil }
        FixtureCheck.check(store.copyNotice?.contains("git stopped") == true && store.diff(ledger) != nil, "a gap that failed to open says why and keeps the diff")
        store.loadWhole(ledger)
        await FixtureWindows.wait("the gap asks again", seconds: 10) { store.isWhole(ledger) }
        FixtureCheck.check(store.copyNotice == nil, "and opens when tapped again, its error gone")

        // With the review on screen, a changed file in a turn's card opens that turn, at that file: not one on screen whose path
        // only ends the same.
        let before = store.list?.scope
        func turned(_ id: UUID) async {
            await FixtureWindows.wait("the turn's diff", seconds: 60) { store.list?.scope == .turn(id: id) && !store.loading }
        }
        ReviewHooks.open(thread: ref, turn: rootTurn, file: "Refund.swift", navigator: navigator)
        await turned(rootTurn)
        ReviewHooks.open(thread: ref, turn: turn, file: refund, navigator: navigator)
        await turned(turn)
        let pushed = navigator.layout == .phone || navigator.padFolded
        FixtureCheck.check((pushed ? store.entry(matching: refund)?.id : store.currentFile) == refund, "a turn's changed file opens while Changes is on screen")
        FixtureCheck.check(store.unlistedComments.map(\.id) == store.comments.map(\.id) && store.comments.count == 1,
              "a comment on a file this scope leaves out is still listed")
        if pushed {
            // Its Edit works where it is listed: there is no diff of its file to open.
            SidebarAutomationsCheck.enableAccessibility()
            if navigator.layout == .phone { navigator[path: navigator.tab].removeLast() } else { navigator.padPath.removeLast() }
            let path = navigator.layout == .phone ? navigator[path: navigator.tab] : navigator.padPath
            func editAction() -> UIAccessibilityCustomAction? {
                SidebarAutomationsCheck.all.first { $0.accessibilityLabel?.contains("Cache the sum.") == true }?
                    .accessibilityCustomActions?.first { $0.name == "Edit" }
            }
            await FixtureWindows.wait("the comment's card", seconds: 10) { editAction() != nil }
            if let edit = editAction() { _ = edit.actionHandler?(edit) }
            await FixtureWindows.wait("its editor", seconds: 10) { SidebarAutomationsCheck.labels().contains("Add comment") }
            let now = navigator.layout == .phone ? navigator[path: navigator.tab] : navigator.padPath
            FixtureCheck.check(SidebarAutomationsCheck.labels().contains("Add comment") && store.draft == "Cache the sum." && now == path,
                  "Edit on it opens its editor in the list")
            store.clearSelection()
        }

        // A turn that fails to load shows why, never the diff on hand, and loads when asked for again.
        failsList.value = 1
        ReviewHooks.open(thread: ref, turn: rootTurn, file: "Refund.swift", navigator: navigator)
        await FixtureWindows.wait("the failed turn", seconds: 20) { refused.value > 0 && store.loadError != nil && !store.loading }
        FixtureCheck.check(store.loadError?.contains("git stopped") == true && store.entries.isEmpty && !store.loaded && store.comments.count == 1,
              "a turn that failed to load shows its error alone, and keeps the comments")
        failsList.value = 0
        ReviewHooks.open(thread: ref, turn: rootTurn, file: "Refund.swift", navigator: navigator)
        await turned(rootTurn)
        FixtureCheck.check(store.loadError == nil && store.entries.map(\.path) == ["Refund.swift"], "and loads when tapped again")

        // The same turn asked for again while the host fails keeps its diff, with the error over it.
        failsList.value = 1
        for _ in 0..<2 {
            let before = refused.value
            if store.loadError == nil { store.refresh() } else { ReviewHooks.open(thread: ref, turn: rootTurn, file: "Refund.swift", navigator: navigator) }
            await FixtureWindows.wait("the failed reload", seconds: 20) { refused.value > before && !store.loading && store.loadError != nil }
        }
        failsList.value = 0
        FixtureCheck.check(store.loaded && store.entries.map(\.path) == ["Refund.swift"], "a turn on hand stays through reloads that fail")

        // A half-written comment stays through its file leaving the diff, and the file is shown when it returns.
        guard let before else { FixtureCheck.check(false, "the first scope"); return }
        store.show(before)
        await FixtureWindows.wait("the first scope", seconds: 60) { store.list?.scope == before && !store.loading }
        store.ensure(ledger)
        await ReviewFixture.until { store.diff(ledger) != nil }
        if let line = store.diff(ledger)?.hunks.flatMap(\.lines).first(where: { $0.text.contains("load()") }) {
            store.select(fileID: ledger, lineID: line.id)
            store.draft = "Half again"
        }
        store.show(turn: rootTurn)
        await turned(rootTurn)
        FixtureCheck.check(store.draft == "Half again" && store.unlistedComments.contains { $0.lineID == store.selection?.lineID }, "a half-written comment stays while its file is gone")
        store.show(before)
        await FixtureWindows.wait("the file is back", seconds: 60) { store.list?.scope == before && !store.loading }
        store.leaveFile()
        FixtureCheck.check(store.draft == "Half again" && store.selection?.fileID == ledger && store.currentFile == ledger, "and is on screen again with its file")

        // Unfolded after Next file, the pane shows the file on screen then, where the comment is being written.
        let folding = MobileNavigator()
        for route in [MobileRoute.thread(ref), .review(.changes(ref, file: nil)), .review(.diff(ref, path: refund))] { folding.open(route) }
        folding.reviewPresentation.state(for: ref).step = .init(path: refund, fileID: ledger)
        store.currentFile = refund
        folding.adopt(.pad)
        FixtureCheck.check(folding.sidePane.isOpen && store.currentFile == store.selection?.fileID, "unfolding keeps the file Next file reached, and its half-written comment")

        // The laptop pose keeps that file above the fold, shut and opened again too.
        let laptop = MobileNavigator()
        laptop.adopt(.pad)
        laptop.open(.thread(ref))
        laptop.poseLaptop(true)
        laptop.open(.review(.diff(ref, path: refund)))
        laptop.reviewPresentation.state(for: ref).step = .init(path: refund, fileID: ledger)
        laptop.adopt(.phone)
        FixtureCheck.check(laptop.homePath.last == .review(.diff(ref, path: refund)) && laptop.diffReached(ref, from: refund) == ledger,
              "shutting from the laptop pose keeps the file Next file reached")
        laptop.adopt(.pad)
        FixtureCheck.check(laptop.sidePane.arrangedDiff == refund && laptop.diffReached(ref, from: refund) == ledger, "and opening again puts it back above the fold")

        // Send takes the saved comments, not the words still being written.
        let sent = await store.sendComments(hosts: app.hosts)
        FixtureCheck.check(sent && store.comments.isEmpty, "Send sends the saved comments")
        FixtureCheck.check(store.draft == "Half again" && store.selection?.fileID == ledger, "and keeps the half-written one")
        print("REVIEW FOLLOW CHECK COMPLETE")
    }
}
