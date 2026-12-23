import SwiftUI
import ShepherdUI
import ShepherdRemote
import ShepherdSidebar

/// What a thread row on the iPhone's Home (and iPhone Duo's closed display) offers without its long press: the menu's Pin, Mute and
/// Delete, under the menu's own abilities (`FleetThreadAbilities`), as swipe actions and as VoiceOver actions.
enum ThreadRowAction: Hashable {
    case pin(pinned: Bool)
    case mute(muted: Bool)
    case delete

    var title: String {
        switch self {
        case .pin(let pinned): pinned ? "Unpin" : "Pin"
        case .mute(let muted): muted ? "Unmute" : "Mute"
        case .delete: "Delete"
        }
    }

    var systemImage: String {
        switch self {
        case .pin(let pinned): pinned ? "pin.slash" : SHGlyph.pin.symbolName
        case .mute(let muted): muted ? "bell" : SHGlyph.mute.symbolName
        case .delete: "trash"
        }
    }

    /// Pin is uncovered by a swipe to the right, the others by a swipe to the left.
    var edge: HorizontalEdge {
        switch self {
        case .pin: .leading
        case .mute, .delete: .trailing
        }
    }

    /// The thread's actions, Delete last. A host that is offline leaves only Pin or Unpin (a pin is this device's).
    @MainActor static func offered(_ thread: AgentRef, hosts: MobileHosts) -> [ThreadRowAction] {
        guard let abilities = FleetThreadAbilities(thread: thread, hosts: hosts) else { return [] }
        var actions: [ThreadRowAction] = []
        if abilities.pin { actions.append(.pin(pinned: SidebarThreads.of(hosts).isPinned(thread))) }
        if let muted = abilities.muted { actions.append(.mute(muted: muted)) }
        if abilities.delete { actions.append(.delete) }
        return actions
    }

    /// The long-press menu runs these too. Delete only opens the menu's confirmation.
    @MainActor func perform(_ thread: AgentRef, hosts: MobileHosts, navigator: MobileNavigator) {
        switch self {
        case .pin:
            SidebarThreads.of(hosts).togglePin(thread)
        case .mute(let muted):
            AgentActions.run("Couldn’t change the thread’s notifications", navigator: navigator) {
                try await AgentActions.mutePushes(thread, !muted, hosts: hosts)
            }
        case .delete:
            navigator.present(.search(.delete(thread)))
        }
    }
}

extension SidebarListRow {
    /// The thread a row draws, whose menu is the thread's; nil for a design's row.
    var threadRef: AgentRef? {
        guard section != .designs, case .remote(let ref) = id else { return nil }
        return AgentRef(host: ref.hostID, agent: ref.agentID)
    }
}

/// A thread row's swipes: the system's, with no full swipe, so a long one does nothing more. At accessibility text sizes a row does
/// not swipe (the system's action labels stay small and the title breaks up), and the long press is the way. `thread` is nil for
/// an element that is not a thread row. `swipeActionsContainer()` is on Home's scroll view.
struct ThreadRowSwipes: ViewModifier {
    let thread: AgentRef?
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.dynamicTypeSize) private var textSize

    func body(content: Content) -> some View {
        let swiped = textSize.isAccessibilitySize ? nil : thread
        let edges = Set(swiped.map { ThreadRowAction.offered($0, hosts: hosts).map(\.edge) } ?? [])
        content
            .modifier(ThreadRowSwipeEdge(thread: edges.contains(.trailing) ? swiped : nil, edge: .trailing))
            .modifier(ThreadRowSwipeEdge(thread: edges.contains(.leading) ? swiped : nil, edge: .leading))
    }
}

/// One edge's swipe, or none for a nil `thread`. The modifier goes with its actions: the system still moves a row whose
/// `swipeActions` are empty, and leaves it out of place, dimmed and deaf to its long press.
private struct ThreadRowSwipeEdge: ViewModifier {
    let thread: AgentRef?
    let edge: HorizontalEdge
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    func body(content: Content) -> some View {
        if let thread {
            content.swipeActions(edge: edge, allowsFullSwipe: false) {
                ThreadRowSwipeButtons(thread: thread, edge: edge, hosts: hosts, navigator: navigator)
            }
        } else {
            content
        }
    }
}

/// One side of a row's swipe. The system draws a side's first action at its outer end, so Delete leads the list.
private struct ThreadRowSwipeButtons: View {
    let thread: AgentRef
    let edge: HorizontalEdge
    let hosts: MobileHosts
    let navigator: MobileNavigator

    var body: some View {
        ForEach(ThreadRowAction.offered(thread, hosts: hosts).filter { $0.edge == edge }.reversed(), id: \.self) { action in
            Button(action.title, systemImage: action.systemImage, role: action == .delete ? .destructive : nil) {
                action.perform(thread, hosts: hosts, navigator: navigator)
            }
            .tint(action == .delete ? nil : Color.sh.textTertiary)
        }
    }
}

/// The same actions as a row's VoiceOver actions, at every text size.
struct ThreadRowAccessibilityActions: View {
    let thread: AgentRef
    let hosts: MobileHosts
    let navigator: MobileNavigator

    var body: some View {
        ForEach(ThreadRowAction.offered(thread, hosts: hosts), id: \.self) { action in
            Button(action.title) { action.perform(thread, hosts: hosts, navigator: navigator) }
        }
    }
}
