import SwiftUI
import ShepherdUI

extension AppLayout {
    static let subagentRowHeight: CGFloat = 60

    // SubagentEdit board: the form behind a subagent's row.
    /// Header buttons: 30 high, 12.5 type, radius 7, 12 in (Save 14).
    static let subagentEditButtonHeight: CGFloat = 30
    static let subagentEditButtonSize: CGFloat = 12.5
    static let subagentEditButtonPadding: CGFloat = 12
    static let subagentEditSavePadding: CGFloat = 14
    static let subagentEditButtonRadius: CGFloat = 7
    /// A profile's text fields: 200pt, and the description 320.
    static let subagentEditFieldWidth: CGFloat = 200
    static let subagentEditWideFieldWidth: CGFloat = 320
    /// Tool chips: 26 high, radius 6, mono 12, 10 in, 6 apart.
    static let subagentEditChipHeight: CGFloat = 24
    static let subagentEditChipSize: CGFloat = 12
    static let subagentEditChipPadding: CGFloat = 8
    static let subagentEditChipGap: CGFloat = 6
    /// Switches: 32 × 18, a 14pt knob 2 in, 10 before the label (12.5) and its note (11.5).
    static let subagentEditSwitchWidth: CGFloat = 32
    static let subagentEditSwitchHeight: CGFloat = 18
    static let subagentEditKnob: CGFloat = 14
    static let subagentEditKnobInset: CGFloat = 2
    static let subagentEditSwitchGap: CGFloat = 10
    static let subagentEditSwitchLabelSize: CGFloat = 12.5
    /// The instructions pane: 1.65 lines of mono 12.5, 14 in and (the project editor's) 12 above and below.
    static let subagentInstructionLineHeight: CGFloat = 20.625
    static let subagentInstructionInset: CGFloat = 14
    static let subagentEditNoteSize: CGFloat = 11.5
}
