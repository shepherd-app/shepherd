import SwiftUI
import ShepherdUI

/// Dimensions of the Projects surfaces (ProjectLead boards), each measured from the unchanged
/// boards (3200x1800 window boards = 1600x900pt; 2880x1800 Settings boards = 1440x900pt).
extension AppLayout {
    // Project settings are drawn as Settings pages (`SettingsPage`, `SettingsGroup`): only the instructions editor has its own
    // height, a card among the Memory page's groups rather than the whole page.
    static let projectInstructionsEditorHeight: CGFloat = 240
    /// The Add designs sheet's list scrolls past this (Projects · Designs "1 · Add designs": about seven rows).
    static let projectDesignsListHeight: CGFloat = 320

    // Overview (ProjectLead-EmptyV2): the column is 850pt wide, 12pt under the toolbar, rows 34pt and
    // suggestions 28pt (the nearest tokens to the board's 33.5 and 29).
    static let projectOverviewWidth: CGFloat = 850
    static let projectOverviewTop: CGFloat = SH.Space.l
    @MainActor static var projectOverviewRow: CGFloat { SH.Height.row + SH.Space.s }
    @MainActor static var projectOverviewSuggestion: CGFloat { SH.Height.row }
}
