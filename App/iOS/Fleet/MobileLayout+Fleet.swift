import SwiftUI
import ShepherdUI

// The Fleet screens' measures (FleetA-phone, iPadFleet, DuoOpenFleet, DuoClosedFleet, DuoBookFleet).
extension MobileLayout {
    /// A detail this wide or wider draws the Macs as cards with their readings and the Send work here menu (iPadFleet);
    /// narrower, as one card of rows (FleetA-phone, and iPhone Duo open or half open).
    static let fleetCardsMinWidth: CGFloat = 700
    /// The least width of a Mac's card before the grid drops a column.
    static let fleetCardMinWidth: CGFloat = 220
    /// Room's gauge is 6pt tall.
    static let fleetRoomBarHeight: CGFloat = SH.Space.s
    /// A Mac's row on iPhone Duo (DuoClosedFleet): 14 above and below, 18 in, the gauge 6 tall over a readings line 18 tall.
    static let fleetRowPaddingVertical: CGFloat = 14
    static let fleetRowPaddingHorizontal: CGFloat = 18
    static let fleetRowBarHeight: CGFloat = 6
    static let fleetRowNameLineHeight: CGFloat = 20
    static let fleetRowFactsLineHeight: CGFloat = 18
    /// A Mac that isn't answering fades (the boards' 0.6).
    static let fleetAsleepOpacity: Double = 0.6
    /// A card's fact label column (iPadFleet's 64pt).
    static let fleetFactLabelWidth: CGFloat = 72
    /// A card's readings (FleetA-phone's 14pt).
    static let fleetFactSize: CGFloat = 14
}

extension MobileLayout {
    /// How often the page reads the fleet while it is on screen, and the sidebar's Fleet row while it shows, in seconds.
    static let fleetPoll: Double = 5
    static let fleetFooterPoll: Double = 30
}
