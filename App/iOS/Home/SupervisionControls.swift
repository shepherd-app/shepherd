import SwiftUI
import ShepherdRemote
import ShepherdUI

@MainActor
extension MobileNavigator {
    func openNextNeedingYou(hosts: MobileHosts) {
        let queues = HomeFeed.of(hosts).supervisionQueues
        let selected = selectedThread.map { FleetRef(host: $0.host, agent: $0.agent) }
        guard let next = queues.nextNeedingYou(after: selected) else { return }
        // Repeated jumps replace the thread they leave, not the Home or inbox underneath it.
        if layout == .phone, case .thread? = self[path: tab].last {
            self[path: tab].removeLast()
        }
        open(.thread(next.agentRef))
    }

    func openReviewQueue(hosts: MobileHosts) {
        guard let first = HomeFeed.of(hosts).supervisionQueues.nextReview() else { return }
        openQueuedReview(first.agentRef)
    }

    /// Only advance the queue still visible in this window, and never on a cancelled or failed action.
    @discardableResult
    func finishQueuedReview(_ current: AgentRef, hosts: MobileHosts) -> Bool {
        guard queuedReview == current, selectedThread == current else { return false }
        if layout == .phone {
            // A Duo shut from the laptop pose keeps the thread arranged, its Changes above the composer.
            let last = self[path: tab].last
            guard last == .review(.changes(current, file: nil)) || (last == .thread(current) && showsArrangedChanges(current)) else {
                return false
            }
        } else if isArranged(current) {
            // No pane in the laptop arrangement: its Changes are above the composer, or pushed over the thread.
            guard padPath.last?.sidePaneTab == .changes || (padPath.isEmpty && showsArrangedChanges(current)) else { return false }
        } else {
            guard sidePane.isOpen, sidePane.tab == .changes else { return false }
        }
        queuedReview = nil
        let finished = FleetRef(host: current.host, agent: current.agent)
        guard let next = HomeFeed.of(hosts).supervisionQueues.nextReview(excluding: finished) else {
            return false
        }
        openQueuedReview(next.agentRef, replacing: current)
        return true
    }

    /// The review above the fold was sent or committed: on to the next in the queue, else back to the transcript. The host
    /// answers later, so only a window still showing that thread's Changes moves.
    func finishArrangedReview(_ ref: AgentRef, hosts: MobileHosts) {
        if !finishQueuedReview(ref, hosts: hosts), selectedThread == ref, showsArrangedChanges(ref) {
            sidePane.arrangedTab = .transcript
        }
    }

    private func openQueuedReview(_ ref: AgentRef, replacing current: AgentRef? = nil) {
        if layout == .phone {
            // Give NavigationStack one path update: its review and the thread beneath it change together.
            let target = Tab.landing(of: .thread(ref), from: tab)
            var path = self[path: target]
            if let current {
                path.removeLast()
                if path.last == .thread(current) { path.removeLast() }
            }
            if path.last != .thread(ref) { path.append(.thread(ref)) }
            path.append(.review(.changes(ref, file: nil)))
            self[path: target] = path
            tab = target
        } else {
            ReviewHooks.open(thread: ref, file: nil, navigator: self)
        }
        queuedReview = ref
    }
}

struct HomeReviewQueueRow: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let count = HomeFeed.of(hosts).supervisionQueues.review.count
        if count > 0 {
            SHListCard(inset: SHListMetrics.iconInset) {
                Button { navigator.openReviewQueue(hosts: hosts) } label: {
                    SHListRow("Review queue", leading: .symbol(SHGlyph.reviewQueue.symbolName), trailing: .value("\(count) to review"))
                }
                .buttonStyle(.shRow(radius: 0))
            }
        }
    }
}
