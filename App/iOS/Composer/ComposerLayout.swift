import SwiftUI
import ShepherdUI

/// The composer's own measures (thread track), beside `MobileLayout`'s.
extension MobileLayout {
    /// An attachment thumbnail's pixels: the chip's 36pt tile at 3x on its short side, whatever the picture's shape (it fills the tile).
    static let attachmentThumbnailPixels = CGSize(width: 240, height: 240)
    /// Space between the composer's parts: the queue, the command list, the chips, the field.
    static let composerSpacing: CGFloat = SH.Space.m
    /// A pill narrower than this (iPhone Duo's column beside its rail: about 349pt; an iPhone's is 358) draws the words over a row of
    /// the buttons (DuoComposerA); so does one narrower than `thinkingPillWidth` with dictation's mic.
    static let narrowPillWidth: CGFloat = 352
    /// A pill narrower than this keeps the model's name and leaves the thinking level out of its chip: the thread column beside an open side
    /// pane is "claude-opus", the one with room "claude-opus Medium" (DuoOpenSidePane, DuoOpenThread).
    static let thinkingPillWidth: CGFloat = 480
    /// The composer's padding under the field.
    static let composerBottom: CGFloat = SH.Space.m
    /// How far the pill's bottom edge sits above the screen's bottom edge (the boards' `.gt-dock` padding, the home indicator's inset
    /// included): an iPhone's 30 (MobileThread), an iPad's 22 (iPadThread). iPhone Duo's boards agree with `composerBottom` above its inset.
    static func composerBottomEdge(compact: Bool) -> CGFloat { compact ? 30 : 22 }
    /// The largest bottom inset that is a home indicator's; a bigger one is the keyboard, which keeps `composerBottom` above it.
    static let homeIndicatorInsetMax: CGFloat = 40
    /// The composer's padding under its pill, so the pill's bottom edge is where the board draws it from the screen's edge. Not where the
    /// bars run down the side (iPhone Duo), nor with the keyboard up, which keep the usual padding above the safe area (nil).
    static func composerBottomPadding(compact: Bool, bottomInset: CGFloat, sideBars: Bool) -> CGFloat? {
        guard !sideBars, bottomInset > 0, bottomInset <= homeIndicatorInsetMax else { return nil }
        return composerBottomEdge(compact: compact) - bottomInset
    }
    /// The Up next rows' most height before they scroll: three rows (a steering one included)
    /// with half of a fourth peeking, at the default text size (scaled with Dynamic Type), and
    /// never more than `queueShare` of the composer's room.
    static let queueRowsMaxHeight: CGFloat = (CGFloat(SHTouchQueueMetrics.visibleRows) + 0.5) * SHTouchQueueMetrics.rowHeight
    static let queueShare: CGFloat = 0.45
    /// An open tray's rows before they scroll, and their share of the composer's room: the
    /// subagents and Up next share one card, so each keeps some of it.
    static let trayRowsMaxHeight: CGFloat = 5.5 * SH.Height.touch
    static let trayShare: CGFloat = 0.35
    /// The tray's share with no Up next under it, so its three rows stand whole (MobileSteer).
    static let trayAloneShare: CGFloat = 0.5
    /// The share of the composer's room a question's text and answers may take before they
    /// scroll; the rest keeps its actions in reach.
    static let questionScrollShare: CGFloat = 0.7
    /// The share of the thread's height the composer may take.
    static let composerShare: CGFloat = 0.65
    /// How often an open editor renews its queued message's hold (the host drops one after two
    /// minutes), as the Mac's does.
    static let queueHoldRenewal: Duration = .seconds(60)
    /// The editor sheet's field: at least this many lines.
    static let queueEditorLines = 3
    /// How long an open editor waits for another composer of its thread to take it over before it closes: a change of shell or
    /// pose builds the composer again.
    static let queueEditorHandOver: Duration = .milliseconds(500)
    /// Older pages the context sheet's Largest and Show summary load, at most, to find an entry.
    static let findPageLimit = 20
}
