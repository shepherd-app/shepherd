import SwiftUI
import ShepherdUI

/// Settings › Apps and its Add app sheet (AppsSettings, AppsAdd boards).
extension AppLayout {
    /// The Quick action tag.
    static let appsTagSize: CGFloat = 11
    static let appsTagHeight: CGFloat = 18
    /// The dashed row of package.json scripts to add.
    static let appsSuggestionHeight: CGFloat = 46
    /// The Add app sheet: 560pt wide, 620pt tall.
    static let appsSheetWidth: CGFloat = 560
    static let appsSheetHeight: CGFloat = 620
    /// The thread toolbar's app chip (GXAppsRun): 9pt in before its glyph or name, then a 16pt rule to the capsule's buttons.
    static let appsChipLeading: CGFloat = 9
    static let appsChipRule: CGFloat = 16
}
