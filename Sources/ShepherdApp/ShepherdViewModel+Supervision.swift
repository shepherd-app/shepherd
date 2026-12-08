import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdUI
import ShepherdSidebar

extension ShepherdViewModel {
    var supervisionQueues: SupervisionQueues<SidebarRowID> { sidebarLists.supervisionQueues }

    var nextNeedingYouRow: SidebarRowID? { supervisionQueues.nextNeedingYou(after: selectedSidebarRow) }

    func supervisionPaletteItems(keys: KeybindingsStore) -> [PaletteItem] {
        let queues = supervisionQueues
        var items: [PaletteItem] = []
        if queues.nextNeedingYou(after: selectedSidebarRow) != nil {
            items.append(PaletteItem(id: "action.nextNeedingYou", kind: .action("nextNeedingYou"), section: .commands,
                                     title: "Next needing you", shortcut: keys.display(.nextNeedingYou), icon: SHGlyph.nextThread.symbolName))
        }
        let count = queues.review.count
        if count > 0 {
            items.append(PaletteItem(id: "action.reviewNext", kind: .action("reviewNext"), section: .commands,
                                     title: "Review next", subtitle: "\(count) to review",
                                     shortcut: keys.display(.reviewNext), icon: SHGlyph.reviewQueue.symbolName))
        }
        return items
    }

    func openNextNeedingYou() {
        guard let nextNeedingYouRow else { return }
        openNeedingYou(nextNeedingYouRow)
    }

    func openPreviousNeedingYou() {
        guard let row = supervisionQueues.previousNeedingYou(before: selectedSidebarRow) else { return }
        openNeedingYou(row)
    }

    /// ⇧⌘↓ and ⇧⌘↑ land in what the thread waits on: a thread waiting on the person gets the keyboard (not a terminal
    /// it last had), and its question takes it with the first option picked, so ↩ answers (`ThreadInput.landsInQuestion`).
    /// ⌘1–9, a click and the palette open a thread as before.
    private func openNeedingYou(_ row: SidebarRowID) {
        selectSidebarRow(row)
        guard selectedSidebarRow == row else { return }
        let waiting: (agent: Agent, input: ThreadInput, remote: Bool)?
        switch row {
        case .local(let id):
            waiting = state.agents.first { $0.id == id }.map { ($0, threadStores.input(for: id), false) }
        case .remote(let ref):
            waiting = remoteHosts.allConnections.first { $0.id == ref.hostID }?.state.agents.first { $0.id == ref.agentID }
                .map { ($0, remoteThreadStores.input(for: ref), true) }
        default:
            waiting = nil
        }
        guard let waiting, waiting.agent.status == .blocked, let pane = waiting.agent.paneID else { return }
        if waiting.remote { remoteFocusedPaneID = pane } else { focusedPaneID = pane }
        waiting.input.landsInQuestion = true
    }

    var reviewQueueCount: Int { supervisionQueues.review.count }

    func openReviewNext(excluding finished: SidebarRowID? = nil) {
        let queues = supervisionQueues
        // An explicit shortcut may reopen the current review when it's the only item left.
        guard let next = queues.nextReview(excluding: finished ?? selectedSidebarRow)
            ?? (finished == nil ? queues.nextReview() : nil) else { return }
        selectSidebarRow(next)
        guard selectedSidebarRow == next else { return }
        openUserReview()
        if let owner = sidePaneOwner, rightPaneContent == .review, subagentInspector.tab(for: owner) == .changes {
            queuedReview = next
        }
    }

    func advanceQueuedReview(for owner: SidePaneOwner?) {
        guard let owner, let queuedReview, selectedSidebarRow == queuedReview, sidePaneOwner == owner,
              rightPaneContent == .review, subagentInspector.tab(for: owner) == .changes else { return }
        self.queuedReview = nil
        openReviewNext(excluding: queuedReview)
    }
}
