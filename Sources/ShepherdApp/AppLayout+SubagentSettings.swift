import SwiftUI
import ShepherdUI

extension AppLayout {
    static let subagentRowHeight: CGFloat = 60

    // SubagentEdit board: the form behind a subagent's row.
    /// A profile's text fields: 200pt, and the description 320.
    static let subagentEditFieldWidth: CGFloat = 200
    static let subagentEditWideFieldWidth: CGFloat = 320
    /// Tool chips: 26 high, radius 6, mono 12, 10 in, 6 apart.
    static let subagentEditChipHeight: CGFloat = 24
    static let subagentEditChipSize: CGFloat = 12
    static let subagentEditChipPadding: CGFloat = 8
    static let subagentEditChipGap: CGFloat = 6
    /// The instructions pane: 1.65 lines of mono 12.5, 14 in and (the project editor's) 12 above and below.
    static let subagentInstructionLineHeight: CGFloat = 20.625
    static let subagentInstructionInset: CGFloat = 14
}
