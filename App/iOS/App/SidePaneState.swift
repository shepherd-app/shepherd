import SwiftUI
import ShepherdRemote

/// A window's side pane beside the thread on regular width (DuoOpenSidePane, DuoSidePaneTabs):
/// whether it is open and on which tab, and the laptop pose's arrangement (DuoLaptop). It lives
/// in the navigator, never in a view's `@State`: the split view builds its columns anew as the
/// hinge moves, and the pane must come back as it was.
@MainActor
@Observable
final class SidePaneState {
    var isOpen = false {
        didSet {
            if oldValue, !isOpen, tab == .changes { leftChanges?() }
            // A side chat lives only while it is open: hiding the pane on it ends it.
            if oldValue, !isOpen, tab == .sideChat { closedSideChat?() }
            if oldValue != isOpen { openChanged?() }
        }
    }
    var tab: PadSidePaneTab = .changes {
        didSet { if isOpen, oldValue == .changes, tab != .changes { leftChanges?() } }
    }
    @ObservationIgnored var leftChanges: (() -> Void)?
    /// The pane was hidden on the thread's side chat (`SideChats`).
    @ObservationIgnored var closedSideChat: (() -> Void)?
    /// The pane opened or closed: the window's sidebar makes room or comes back (`MobileNavigator.syncPadColumns`).
    @ObservationIgnored var openChanged: (() -> Void)?
    /// The thread in the laptop arrangement (DuoLaptop, DuoLaptopOpen): it takes the window, the
    /// transcript above the composer, until Back. Nil otherwise.
    var arranged: AgentRef? {
        willSet { if newValue != arranged { arrangementWillChange?() } }
        didSet {
            // Another thread's diff is not this one's.
            if oldValue != arranged { arrangedDiff = nil }
            if oldValue != nil, arranged == nil { arrangementEnded?() }
        }
    }
    /// Entering or leaving the arrangement rebuilds the thread (`MobileNavigator.keepComposerFocus`).
    @ObservationIgnored var arrangementWillChange: (() -> Void)?
    @ObservationIgnored var arrangementEnded: (() -> Void)?
    /// What the arrangement's switch holds above the composer. Leaving Changes there leaves them as hiding the pane on them does.
    var arrangedTab: ArrangedTab = .transcript {
        didSet {
            guard oldValue == .changes, arrangedTab != .changes else { return }
            arrangedDiff = nil
            if arranged != nil { leftChanges?() }
        }
    }
    /// The file whose diff was opened over the arrangement's Changes (Next file moves on from it, `ReviewPresentation.step`); nil
    /// shows the list.
    var arrangedDiff: String?

    func show(_ tab: PadSidePaneTab) {
        if self.tab != tab { self.tab = tab }
        if !isOpen { isOpen = true }
    }
}

/// The laptop arrangement's switch (DuoLaptop, DuoLaptopChanges).
enum ArrangedTab: Equatable {
    case transcript, changes, terminal
}

struct SidePaneDestination: View {
    let route: SidePaneRoute

    var body: some View {
        switch route {
        case .files(let ref):
            // Where the bars run down the side (iPhone Duo) the tab bar stays on a pushed screen (DuoClosedThreadMenu).
            VerticalBars { bars in ThreadFilesScreen(thread: ref).toolbar(bars ? .automatic : .hidden, for: .tabBar) }
        case .sideChat(let ref): SideChatPane(thread: ref).navigationTitle("Side chat").navigationBarTitleDisplayMode(.inline)
        }
    }
}
