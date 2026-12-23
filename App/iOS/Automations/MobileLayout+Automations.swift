import SwiftUI
import ShepherdUI

extension MobileLayout {
    /// The iPad list beside an automation's detail (iPadAutomations).
    static let automationsListWidth: CGFloat = 340
    /// The prompt's editor, before it grows.
    static let automationPromptMinHeight: CGFloat = 140
    /// The detail's readable measure on iPad.
    static let automationDetailMaxWidth: CGFloat = 640
    /// The narrowest iPad detail column that takes LoopsPad's insets and its five-step strip; a narrower one
    /// (an open iPhone Duo's) has the phone's gutter and step rows. The width the strip needs grows with the text size,
    /// so at accessibility sizes it passes `automationDetailMaxWidth` and every column has step rows.
    static let automationDetailWideWidth: CGFloat = 460

    /// A fact's label column and text (iPadAutomations' "Status", "Runs on").
    static let automationFactLabelWidth: CGFloat = 110
    static let automationFactSize: CGFloat = 14
    /// The detail's action pill, and the rule between its words.
    static let automationActionHeight: CGFloat = 52
    static let automationActionDivider: CGFloat = 20

    /// A Goal loop's value now, large over its chart (LoopPhone's "412"), and its unit beside it.
    static let loopValueSize: CGFloat = 40
    static let loopUnitSize: CGFloat = 17
    /// The chart under it.
    static let loopChartHeight: CGFloat = 96
    /// A journal entry's day column ("Yesterday", "Today" over "09:15").
    static let loopJournalDayWidth: CGFloat = 76
    /// The loop editor's target and unit fields.
    static let loopTargetWidth: CGFloat = 96
    static let loopUnitWidth: CGFloat = 64
    /// How many journal entries the loop's detail shows before All.
    static let loopDetailEntries = 2
}
