import SwiftUI
import ShepherdUI

/// The iOS client's own dimensions, beside Shepherd Design's scales (the Mac's AppLayout). A track
/// adds its screen's measures in its own folder, as an extension of this enum, so no two
/// tracks edit one file.
enum MobileLayout {
    /// The side gutter of every screen (the boards' 16pt).
    static let gutter: CGFloat = SH.Space.xl
    /// Space between the blocks of a screen: sections, cards, turns.
    static let blockSpacing: CGFloat = SH.Space.l
    /// A thread's turns.
    static let turnSpacing: CGFloat = SH.Space.xxl
    /// How long a following transcript must be quiet before it is judged stranded (`ThreadTailGuard`), how long a step of the walk
    /// back to its rows waits for them to be realized, how many steps a walk takes at most, how many walks in a row are tried
    /// before it rests, how long it rests, and the smallest page worth walking by.
    static let tailGuardQuiet: Duration = .milliseconds(150)
    static let tailGuardStep: Duration = .milliseconds(40)
    static let tailGuardSteps = 40
    static let tailGuardAttempts = 6
    static let tailGuardRest: Duration = .seconds(3)
    static let tailGuardMinimumPage: CGFloat = 50
    /// How long a transcript counts as just appeared: it goes at once to the rows its stack placed when none is in view (`ThreadTailGuard`).
    static let tailGuardMount: Duration = .seconds(1)
    /// How long after a landing the bottom marker is handed back to SwiftUI (ThreadTailHold): the layout of the rows that joined has settled.
    static let tailHoldWait: Duration = .milliseconds(500)
    /// How long a new thread's start may take before the form says "Starting…": past a normal start, as on the Mac
    /// (`AppLayout.startingIndicatorDelay`).
    static let startingIndicatorDelay: Duration = .seconds(2)
    /// The parts inside one agent turn.
    static let turnItemSpacing: CGFloat = SH.Space.l
    /// Lines inside a work group.
    static let activitySpacing: CGFloat = SH.Space.xxs
    /// A readable measure on iPad; the phone uses its full width.
    static let threadMaxWidth: CGFloat = 780
    /// A thread's column on iPad and iPhone Duo (every iPad board's `.gpad-col`: 680pt, its composer as wide).
    static let padThreadColumn: CGFloat = 680
    /// The iPad thread's and composer's side gutters (iPadThread's 24pt; the phone keeps `gutter`).
    static let padThreadGutter: CGFloat = SH.Space.xxl
    /// The round Show sidebar button in a thread's header beside an open side pane (DuoOpenSidePane's 40pt).
    static let padHeaderButton: CGFloat = 40
    /// The thread details pill (TDPhoneB, TDDuo): 12pt under the bar, as asked, so it never touches the title.
    static let detailsPillTop: CGFloat = SH.Space.l
    /// The card's subagent rows before they scroll.
    static let detailsSubagentsShown = 4
    /// A thread this wide docks the whole card at its right (TDPad), the transcript in the rest; narrower, the pill.
    static let detailsDockWidth: CGFloat = 840
    /// A note's indent from its rule.
    static let noteIndent: CGFloat = SH.Space.m
    /// The iPad sidebar's column beside the thread, in landscape (iPadThread: the card 304 wide, 8 from each edge), and as it slides over the
    /// thread in portrait (iPadSidebar: the same card).
    static let sidebarWidth: CGFloat = 320
    static let sidebarOverlayWidth: CGFloat = 320
    /// The iPad boards' status line: their screens start 26pt down (`.gpad-bar{top:26px}`).
    static let padStatusLine: CGFloat = 26
    /// Where the iPad sidebar card's top bar starts, in the card (iPadSidebar: its 40pt buttons centred 56pt from the window's top, in the
    /// 52pt bar, under the card's 8pt inset). The system's status line leaves less on its own.
    static let padSidebarBarTop: CGFloat = 22
    /// What the key window's top edge leaves for the system's status line, read as a screen is made.
    @MainActor static var windowTopInset: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)?.safeAreaInsets.top ?? 0
    }
    /// iPhone Duo folded shut: the system's bars run down the display's side in a strip 85pt wide, where the DuoClosed boards leave 100
    /// (their column is 366pt of the 466); the screens keep to the boards' column. Open, the boards' strip (96) and the system's agree.
    static let duoClosedStripExtra: CGFloat = 15
    /// iPhone Duo's sidebar column when the inner display is flat (DuoOpenThread: the card 284 wide); half open it ends at the fold.
    static let duoSidebarWidth: CGFloat = 300
    /// The narrowest detail an iPad list keeps beside it (`PadListDetail`); narrower, the screen
    /// shows the list alone, its rows pushing their detail.
    static let splitDetailMinWidth: CGFloat = 280
    /// A list row: the boards' 52pt, never under the touch minimum.
    static let rowHeight: CGFloat = SHListMetrics.rowHeight
    /// A two-line row (a title over a status line).
    static let twoLineRowHeight: CGFloat = 56
    /// The status dot in rows and headers.
    static let statusDot: CGFloat = 8
    /// A card's corner (the boards' 16pt).
    static let cardRadius: CGFloat = SHListMetrics.cardRadius
}

// MARK: Pairing (Add a Mac)

extension MobileLayout {
    /// A box of the pairing code: the display size in mono, a touch target tall.
    static let pairDigitWidth: CGFloat = 44
    static let pairDigitHeight: CGFloat = 56
    /// The gap between the code's two groups of three.
    static let pairDigitGroupGap: CGFloat = SH.Space.l
}
