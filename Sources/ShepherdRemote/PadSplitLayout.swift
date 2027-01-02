import CoreGraphics

/// The iPad split view's shape (iPadThread, iPadPortrait boards): side by side, or the sidebar
/// sliding over the thread; and where the thread's side pane goes (DuoOpenSidePane, DuoBookSidePane).
public enum PadSplitLayout {
    /// Whether the sidebar slides over the thread: a window taller than it is wide (portrait, or a
    /// narrow Split View or Stage Manager window). `window` is the window's whole size, measured
    /// with the keyboard ignored: the keyboard shortens what content has left, and taking that
    /// for the window's shape turned a portrait iPad into a landscape one the moment the composer
    /// took focus, which restyled the split view and dropped the focus again.
    public static func sidebarOverlays(window: CGSize) -> Bool {
        window.width < window.height
    }

    // MARK: Sidebar swipes

    /// How far, or how fast, a swipe has to go to show or hide the overlaid sidebar.
    public static let sidebarSwipeDistance: CGFloat = 60
    public static let sidebarSwipeFlick: CGFloat = 300

    /// Whether a drag on the sidebar's card or scrim starts putting it away: leftward, and more sideways than not.
    public static func sidebarSwipeBegins(velocity: CGPoint) -> Bool {
        -velocity.x > abs(velocity.y)
    }

    /// Whether the swipe shows (`opening`) or hides the sidebar as the finger lifts: far enough or flicked that way, and not
    /// flicked back.
    public static func sidebarSwipeTakes(translation: CGFloat, velocity: CGFloat, opening: Bool) -> Bool {
        let way: CGFloat = opening ? 1 : -1
        let speed = velocity * way
        return speed > -sidebarSwipeFlick && (translation * way > sidebarSwipeDistance || speed > sidebarSwipeFlick)
    }

    // MARK: Side pane (the Mac's `ShellLayout.rightPane`)

    /// The thread keeps at least this beside a docked pane.
    public static let threadMinWidth: CGFloat = 400
    /// The pane is never narrower than this, nor wider than `paneMaxFraction` of its column, nor
    /// wider than `paneDefaultWidth`.
    public static let paneMinWidth: CGFloat = 380
    public static let paneDefaultWidth: CGFloat = 600
    public static let paneMaxFraction: CGFloat = 0.5
    /// The hairline between the thread and the pane.
    public static let dividerWidth: CGFloat = 1
    /// The narrowest column that docks the pane beside the thread.
    public static let paneDockThreshold = threadMinWidth + dividerWidth + paneMinWidth

    /// Where the side pane goes in a column `column` wide.
    public enum PaneDock: Equatable, Sendable {
        /// Beside the thread, `width` wide; the thread takes the rest.
        case beside(width: CGFloat)
        /// The column is too narrow for both: the pane takes it, the thread behind it.
        case alone
    }

    /// The pane in a detail column `column` wide: docked while the thread keeps 400 and the pane
    /// 380, at most half the column and 600; narrower, it takes the column.
    public static func pane(column: CGFloat) -> PaneDock {
        guard column >= paneDockThreshold else { return .alone }
        let widest = min(column * paneMaxFraction, column - dividerWidth - threadMinWidth)
        return .beside(width: min(paneDefaultWidth, max(paneMinWidth, widest)))
    }

    /// Whether a docked sidebar `sidebar` wide still fits beside the thread and its open pane in
    /// a window `window` wide. It doesn't on iPhone Duo's inner display (951pt beside a 300pt
    /// sidebar), so opening the pane hides the sidebar, which comes back over the thread on
    /// demand, as in a narrow Mac window. A wide iPad keeps both.
    public static func sidebarFitsBesidePane(window: CGFloat, sidebar: CGFloat) -> Bool {
        window - sidebar - dividerWidth >= paneDockThreshold
    }

    // MARK: Across the hinge

    /// Whether a flat hinged display (iPhone Duo) splits a column `column` wide at its middle: only
    /// where the pane would dock. Held upright the column is too narrow and the hinge runs across
    /// it, so the pane takes the column. By width alone: the keyboard changes the height.
    public static func splitsAtMiddle(column: CGFloat) -> Bool { pane(column: column) != .alone }

    /// Unfolding (compact to regular) with a thread's screens pushed over it: the screens on top
    /// that are side-pane tabs (Changes, a diff, Terminal, Subagents, a run, Files, Browser) leave
    /// the stack and the pane opens beside the thread on the topmost one's tab. `tabs` is the
    /// pushed stack, each screen's tab or nil for one that isn't a tab. Nil when the top screen
    /// isn't a tab, so the stack stays as it is.
    public static func unfold(_ tabs: [PadSidePaneTab?]) -> (keep: Int, tab: PadSidePaneTab)? {
        guard let top = tabs.last ?? nil else { return nil }
        let keep = tabs.lastIndex { $0 == nil }.map { $0 + 1 } ?? 0
        return (keep, top)
    }
}

/// Where an iPad or iPhone Duo thread shows its details card (where it runs, the branch, Changes, subagents).
public enum ThreadDetailsPlacement: Equatable, Sendable {
    /// Nothing to show.
    case hidden
    /// The folded pill under the bar, over the transcript.
    case pill
    /// The card docked at the thread's right (a wide iPad).
    case dock
    /// Nothing over the thread: the bar's side pane button floats the card over the conversation (iPhone Duo's inner display,
    /// where a docked card left the transcript half the width).
    case inspector

    /// `innerDisplay`: iPhone Duo open or half open, at regular width. `width` is the thread's column, `dockWidth` the least
    /// that docks the card.
    public init(shows: Bool, innerDisplay: Bool, width: CGFloat, dockWidth: CGFloat) {
        self = !shows ? .hidden : innerDisplay ? .inspector : width >= dockWidth ? .dock : .pill
    }

    /// Whether the inspector's button says there is something to look at: files changed on the branch or not yet committed.
    /// New commits on the base are not the thread's changes.
    public static func marksChanges(additions: Int, deletions: Int, changedFiles: Int) -> Bool {
        BranchChangesRow(additions: additions, deletions: deletions, changedFiles: changedFiles) != .none
    }
}

/// The side pane's tabs (DuoSidePaneTabs board; the Mac's `SidePaneTab`): Changes, Files,
/// Terminal, Subagents and Browser, and Side chat while the thread has one (`/btw`). The Mac's tabs take their names and glyphs here;
/// its terminal is a tab under the thread instead, and it adds Pull request and Design.
public enum PadSidePaneTab: String, CaseIterable, Codable, Hashable, Sendable {
    case changes, files, terminal, subagents, browser, sideChat

    public var title: String {
        switch self {
        case .changes: "Changes"
        case .files: "Files"
        case .terminal: "Terminal"
        case .subagents: "Subagents"
        case .browser: "Browser"
        case .sideChat: "Side chat"
        }
    }

    public var systemImage: String {
        switch self {
        case .changes: "plus.forwardslash.minus"
        case .files: "folder"
        case .terminal: "apple.terminal"
        case .subagents: "person.2"
        case .browser: "globe"
        case .sideChat: "bubble.left.and.bubble.right"
        }
    }
}
