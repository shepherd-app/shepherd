import SwiftUI
import ShepherdUI

/// Settings' own measures (home track): the boards' MobileSettings, MobileInstructions,
/// MobileInstructionsEdit, MobileSkills, MobileExperiments and iPadSettingsInstructions.
extension MobileLayout {
    // MARK: The iPad's list beside the page

    /// The list column.
    static let settingsListWidth: CGFloat = 300

    // MARK: The boards' parts (SettingsParts)

    /// A card's corners (the boards' 16pt).
    static let settingsCardRadius: CGFloat = SH.Radius.xxl
    /// A row: 52pt at least, 16pt in at the sides, 10pt above and below its text.
    static let settingsRowHeight: CGFloat = 52
    static let settingsSpaceIcon: CGFloat = 24
    static let settingsRowInset: CGFloat = SH.Space.xl
    static let settingsRowPadding: CGFloat = SH.Space.m + SH.Space.xxs
    /// The column a row's leading glyph sits in, and that glyph.
    static let settingsLeadingWidth: CGFloat = 28
    static let settingsGlyphSize: CGFloat = 16
    /// A row's chevron.
    static let settingsChevronSize: CGFloat = 14
    /// A caption, a note, a value, a lead: the boards' 13pt.
    static let settingsCaptionSize: CGFloat = 13
    /// The page title's tracking (-.02em), and the iPad bar: 52pt, its title 18pt, 24pt in on the list and 32 on a page.
    static let settingsHeadingTracking: CGFloat = 0.02
    /// The lead sits 10pt under the title (the boards' -10pt margin over the section gap).
    static let settingsLeadPull: CGFloat = SH.Space.l - SH.Space.xxs
    static let settingsPadBarHeight: CGFloat = 52
    static let settingsPadBarTitleSize: CGFloat = 18
    static let settingsPadBarInset: CGFloat = SH.Space.xl + SH.Space.m
    static let settingsPadPageInset: CGFloat = SH.Space.xxxl
    /// Between a page's groups.
    static let settingsSectionSpacing: CGFloat = SH.Space.xl + SH.Space.xs

    // MARK: Rows

    /// A row's note (the boards' 13 on 18pt lines), its `code` a step smaller.
    static let settingsNoteSize: CGFloat = 13
    static let settingsNoteCodeSize: CGFloat = 12
    static let settingsNoteLineHeight: CGFloat = 1.38
    /// A menu's value before it truncates.
    static let settingsMenuMaxWidth: CGFloat = 150

    // MARK: Instructions

    /// A file's row (a name over its note).
    static let instructionsFileRowHeight: CGFloat = 64
    /// How many earlier saves of each file the phone's History lists.
    static let instructionsHistoryPerFile = 2
    /// The phone's editor: mono 13 on 21pt lines.
    static let instructionsPhoneTextSize: CGFloat = 13
    static let instructionsPhoneLineHeight: CGFloat = 21
    static let instructionsPhoneGutter: CGFloat = 40
    /// The iPad's editor: mono 14 on 26pt lines.
    static let instructionsPadTextSize: CGFloat = 14
    static let instructionsPadLineHeight: CGFloat = 26
    static let instructionsPadGutter: CGFloat = 34
    /// Line numbers, in the gutter.
    static let instructionsNumberSize: CGFloat = 10.5
    /// Between the numbers and the text, and after the text.
    static let instructionsGutterGap: CGFloat = SH.Space.m
    /// The phone's text starts 52pt in (MobileInstructionsEdit: a 16pt margin, the 24pt line numbers, 12 between) and keeps 16 at the end.
    static let instructionsPhoneGutterGap: CGFloat = SH.Space.xl
    /// Above the first line and below the last.
    static let instructionsEditorInset: CGFloat = SH.Space.m + SH.Space.xxs
    /// Dynamic Type grows the editor's text this far, so a line still holds a sentence.
    static let instructionsMaximumTextSize: CGFloat = 22
    /// The iPad's editor at its shortest.
    static let instructionsEditorMinHeight: CGFloat = 250
    /// Between the iPad page's blocks.
    static let instructionsPadSpacing: CGFloat = SH.Space.xl
    /// History's popover.
    static let instructionsHistoryWidth: CGFloat = 360
    static let instructionsHistoryMaxHeight: CGFloat = 440

    // MARK: Experiments

    /// A waiting line, in mono 13.
    static let suggestionLineHeight: CGFloat = 1.45

    /// The space overview shows the first few lines without taking over the page.
    static let spaceInlineEditorHeight = SH.Height.touch * 3

    // MARK: Skills

    /// A skill's row (MobileSkills): its name in sans 15 bold over its description at 12.5, 3pt
    /// apart, at least 58pt.
    static let skillRowHeight: CGFloat = 60
    static let skillNameSize: CGFloat = 15
    /// The chevron's column at a skill row's end (the row opens the skill).
    static let skillChevronSlot: CGFloat = SH.Space.xl
    static let skillSummarySize: CGFloat = 13
    static let skillLineSpacing: CGFloat = 3
    /// The switch at a row's end (`SHSwitch` is 30pt wide), kept clear of the row's text.
    static let skillSwitchSlot: CGFloat = 52
    /// A search result's status at its end: Install, Installed, Update, or "1 of 3 hosts".
    static let skillStatusSlot: CGFloat = 96
    /// A skill's name over its detail or its preview.
    static let skillTitleSize: CGFloat = 17
    /// A previewed SKILL.md: its first 60 lines in mono 12 on 19pt lines, numbered in a 28pt
    /// column, under a 36pt header.
    static let skillPreviewLines = 60
    static let skillPreviewTextSize: CGFloat = 12
    static let skillPreviewLineHeight: CGFloat = 19
    static let skillPreviewGutter: CGFloat = 28
    static let skillPreviewHeaderHeight: CGFloat = 36
    /// Add from repo's field.
    static let skillRepoFieldHeight: CGFloat = 44

    // MARK: Hooks

    /// A hook's row on the phone (MobileHooks): two lines of command over its matcher and source.
    static let hookRowHeight: CGFloat = 64
    /// A hook's row on the iPad and a file's row in Sources (iPadHooks, MobileHookSources).
    static let hookCompactRowHeight: CGFloat = 56
    /// The matcher chip's height on the iPad and in Matches.
    static let hookPadChipHeight: CGFloat = 22
    /// Sources' format and state columns.
    static let hookPadFormatWidth: CGFloat = 110
    static let hookPadStateWidth: CGFloat = 220
    /// The state column never narrower than "Loaded · 12 hooks"; a long reason wraps.
    static let hookPadStateMinWidth: CGFloat = 140
    /// The edit form: its labels' column (When, Saved in, Matcher; also the time limit's), mono 14
    /// in its fields.
    static let hookLabelWidth: CGFloat = 96
    /// A test's Output stream scrolls past this height.
    static let hookOutputHeight: CGFloat = 200
    static let hookFieldMonoSize: CGFloat = 14
    /// The JSON pane: mono 12 at least 240pt.
    static let hookJSONSize: CGFloat = 12
    static let hookJSONMinHeight: CGFloat = 240
    /// A file's state dot.
    static let hookDot: CGFloat = 6
    /// Hooks | Sources beside the iPad's list.
    /// A form field's text in the edit sheet.
    static let hookFieldTextSize: CGFloat = 14
    static let hookPadSegmentsWidth: CGFloat = 190
}
