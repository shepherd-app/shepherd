import SwiftUI
import ShepherdUI

/// Settings ▸ Fleet and its sheets (FleetPair, FleetStates' Join a fleet, Add a device).
extension AppLayout {
    /// Add a Mac: 520pt wide (FleetPair).
    static let fleetPairWidth: CGFloat = 520
    /// A digit of the code: 40 by 48pt, the display size in mono.
    static let fleetDigitWidth: CGFloat = 40
    static let fleetDigitHeight: CGFloat = 48
    /// The gap between the code's two groups of three, beyond the digits' own.
    static let fleetDigitGroupGap: CGFloat = SH.Space.l
    static let fleetDigitSize: CGFloat = 22
    /// A way's controls sit 10pt under what it says.
    static let fleetWayGap: CGFloat = 10
    /// Join a fleet (FleetStates): the code in mono at 40pt, its two groups of three a space apart.
    static let fleetJoinWidth: CGFloat = 460
    static let fleetJoinCodeSize: CGFloat = 28
    static let fleetJoinCodeTracking: CGFloat = 2.2
    /// Add a device: the QR of the same code, a square this many points a side.
    static let fleetQRSize: CGFloat = 171
    /// The corner.
    static let fleetQRRadius: CGFloat = 10
    /// A Macs row's status dot.
    static let fleetDotSize: CGFloat = 6

    // The Fleet page (FleetA).
    /// The Mac's tile in its detail: 40pt (FleetA).
    static let fleetTileSize: CGFloat = 40
    /// The page: its body sits 28pt from the sidebar, the list 300pt wide beside the detail 24pt on (the boards' `.gfl`).
    static let fleetPageLeading: CGFloat = 28
    static let fleetListWidth: CGFloat = 300
    static let fleetBodyGap: CGFloat = SH.Space.xxl
    /// A Mac's row: 48pt at least, its glyph in an 18pt slot, 10pt in from the list's sides.
    static let fleetRowHeight: CGFloat = 48
    static let fleetRowGlyph: CGFloat = 18
    static let fleetRowInset: CGFloat = 10
    /// The detail card: padded 28 at the sides, its title 18pt, the tile 14pt before the name, a meter 120pt wide.
    static let fleetDetailInset: CGFloat = 28
    static let fleetDetailTitle: CGFloat = 18
    static let fleetHeadGap: CGFloat = 14
    static let fleetMeterWidth: CGFloat = 120
    /// The lone Mac's invitation (FleetEmpty): a 56pt tile, a 20pt title, 480pt wide.
    static let fleetInviteTile: CGFloat = 56
    static let fleetInviteTitle: CGFloat = 20
    static let fleetInviteWidth: CGFloat = 480
    /// The rule between the header capsule's words, and a prose line's extra leading (the boards' 19pt lines).
    static let fleetCapsuleRule: CGFloat = 16
    static let fleetProseSpacing: CGFloat = 4
    /// A fact row's label column, and the readings' value column.
    static let fleetFactLabelWidth: CGFloat = 120
    /// Room's gauge is 6pt tall, the CPU and memory gauges 4pt.
    static let fleetRoomBarHeight: CGFloat = 6
    static let fleetMetricBarHeight: CGFloat = 4
    /// The sending card's progress bar.
    static let fleetSendBarHeight: CGFloat = 6
    /// Ignored files · Per space…: the list of paths a space keeps home or sends.
    /// Ignored files · Per space…: a 480pt sheet, its text boxes 76pt tall with mono 12 inside.
    static let fleetExcludesWidth: CGFloat = 480
    static let fleetExcludeTextSize: CGFloat = 12
    static let fleetExcludeEditorInset: CGFloat = 10
    static let fleetExcludeEditorHeight: CGFloat = 52
    static let fleetExcludeLine: CGFloat = 19
    static let fleetExcludeEditorPadding: CGFloat = 34
    static let fleetExcludeMaxLines = 6
    /// The sidebar's Fleet corner (the boards' `.flt`): the header 30pt tall, a Mac's row 26pt.
    static let fleetCornerHeaderHeight: CGFloat = 30
    static let fleetCornerRowHeight: CGFloat = 26
    /// A Mac's dot and the gap after it (the boards' `.gd`, `.flr`).
    static let fleetCornerDot: CGFloat = 6
    static let fleetCornerRowGap: CGFloat = 9
    /// An asleep Mac's hollow dot.
    static let fleetCornerDotStroke: CGFloat = 1

    // The Check tab (FleetCheck): the grid beside a panel.
    /// The panel's width, the grid's head and its rows' least height.
    static let fleetCheckPanelWidth: CGFloat = 340
    /// The panel is padded 18 at its sides and bottom.
    static let fleetCheckPanelInset: CGFloat = 18
    static let fleetCheckHeadHeight: CGFloat = 40
    static let fleetCheckRowHeight: CGFloat = 42
    /// The grid's columns: the thing's name is this many times a Mac's column.
    static let fleetCheckNameWeight: CGFloat = 1.5

    // Dispatch cards in a thread (FleetDispatch, FleetStates) and the dispatched thread (FleetRemote).
    /// The From box's dash.
    static let fleetFromDash: [CGFloat] = [4, 3]
    /// A sent thread as one line in the thread that sent it (FleetDispatch): 36pt tall, its arrow in a 14pt slot.
    static let fleetCompactRowHeight: CGFloat = 32
    static let fleetCompactRowGlyph: CGFloat = 14
    /// The thread behind an offline banner fades to this.
    static let fleetOfflineOpacity: Double = 0.6

    // Moving a thread to another Mac (FleetMove).
    /// A step's mark column in the progress card.
    /// A step's row is 28pt, the card padded 20.
    static let fleetMoveStepHeight: CGFloat = 28
    static let fleetMoveCardInset: CGFloat = 20
}
