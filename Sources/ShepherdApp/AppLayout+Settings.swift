import SwiftUI
import ShepherdUI

/// Settings and the sheets: the Settings modal (a 220pt nav beside one 620pt column; Spaces
/// fills the area) and the size of every modal.
extension AppLayout {
    // Settings
    /// The modal (SettingsModal): 980 × 680, at least 32pt inside a smaller window.
    static let settingsModalWidth: CGFloat = 980
    static let settingsModalHeight: CGFloat = 680
    static let settingsModalMargin: CGFloat = SH.Space.xxxl
    /// The page's one column, 56pt under the top.
    static let settingsColumnWidth: CGFloat = 620
    static let settingsTop: CGFloat = 44
    static let settingsFadeHeight: CGFloat = SH.Space.xxxl
    /// Between the controls at a row's end (a menu, then a button).
    static let settingsControlsSpacing: CGFloat = SHCardRowMetrics.settingsHorizontalPadding
    /// A sub-page's "‹ Parent" link sits this far above the column's top.
    static let settingsUpLinkLift: CGFloat = 23
    static let settingsUpLinkDrop: CGFloat = 1
    static let settingsBottom: CGFloat = SH.Space.xxxl + SH.Space.xl
    /// An editor drill-in's card: at least this tall.
    static let settingsEditorHeight: CGFloat = 420
    /// What the column keeps around an editor card that fills the window: the top margin, the title and the bottom margin.
    static let settingsEditorChrome: CGFloat = 56 + 44 + SH.Space.xxxl + SH.Space.xl
    /// A group's footnote line height.
    static let settingsFootnoteLineHeight: CGFloat = 1.42
    /// A remote host's address in its row ("orbit.starlight.internal:7433"): mono 12.
    static let settingsAddressSize: CGFloat = 12
    /// A quiet note in a row's control spot ("Not on Kestrel yet"): Geist 12 in `textTertiary`.
    static let settingsQuietNoteSize: CGFloat = 12
    /// Between the page header and each group, and between groups.
    static let settingsGroupSpacing: CGFloat = SH.Space.xxl + SH.Space.xs
    /// A page's title (18/600).
    static let settingsTitleSize: CGFloat = 18
    /// An editor card's header (`gs-edh`): 40pt, 14pt in and between, "Edited" pulled 6pt toward the name.
    static let settingsEditorHeaderHeight: CGFloat = 40
    static let settingsEditorHeaderInset: CGFloat = 14
    static let settingsEditorHeaderGap: CGFloat = 14
    static let settingsEditorEditedPull: CGFloat = 6
    static let settingsTitleLine: CGFloat = 27
    /// A group's label line.
    static let settingsGroupHeaderHeight: CGFloat = 18
    /// A row's content, density-scaled; the row adds 6pt above and below (`SHCardRowFrame`).
    @MainActor static var settingsRowMinHeight: CGFloat { SH.Height.scaled(SHCardRowMetrics.settingsMinHeight) }
    /// Settings ▸ Keyboard: a changed shortcut's Reset, in Geist 12.
    static let shortcutResetSize: CGFloat = 12
    /// The page's explanation: 13.5/1.5.
    static let settingsExplanationLineHeight: CGFloat = 1.5
    /// Text fields in a row (the Settings boards' 240pt, a port 100).
    static let settingsFieldWidth: CGFloat = SHSettingsControlMetrics.fieldWidth
    /// A popup's least width in a sheet (the Controls board's); on a Settings page a popup fits
    /// its value.
    static let settingsPopupWidth: CGFloat = 200
    /// Wide pages fill the detail area, this far in from its sides.
    static let settingsWideSides: CGFloat = 40

    // Settings ▸ Instructions.
    /// The editor: mono 12.5 on 21pt lines, 10pt above and below, a 34pt gutter of mono 10.5
    /// numbers 12pt before the text.
    static let instructionsEditorTextSize: CGFloat = 12.5
    static let instructionsEditorLineHeight: CGFloat = 20
    static let instructionsEditorInset: CGFloat = 10
    static let instructionsGutterWidth: CGFloat = 34
    static let instructionsNumberSize: CGFloat = 10.5
    static let instructionsGutterGap: CGFloat = SH.Space.l
    /// History: rows at least 30pt, the date in a 60pt mono column, Geist 12; the History
    /// popover's width and the most it grows before it scrolls.
    static let instructionsHistoryRowMinHeight: CGFloat = 30
    static let instructionsHistoryDateWidth: CGFloat = 60
    static let instructionsHistoryTextSize: CGFloat = 12
    static let instructionsHistoryPopoverWidth: CGFloat = 380
    static let instructionsHistoryPopoverMaxHeight: CGFloat = 340

    // Settings ▸ Skills (SettingsSkills).
    /// Its cards: 10pt corners.
    static let skillsCardRadius: CGFloat = 10
    /// A list's header.
    static let skillsHeaderHeight: CGFloat = 32
    static let skillsSummarySize: CGFloat = 12.5
    /// Notes: 12/1.45.
    static let skillsNoteSize: CGFloat = 12
    static let skillsNoteLineHeight: CGFloat = 1.45

    // Browse skills.sh and Add from repo (SettingsSkillsBrowse, SettingsSkillsSearch,
    // SettingsSkillsRepo): a 1200 × 860 sheet (860 × 600 at least); Add from repo's picker is
    // 560pt wide beside the preview.
    static let skillsSheetWidth: CGFloat = 920
    static let skillsSheetHeight: CGFloat = 800
    static let skillsSheetMinWidth: CGFloat = 860
    static let skillsSheetMinHeight: CGFloat = 600
    static let skillsSheetListWidth: CGFloat = 500
    // Browse's results stay narrower than Add from repo's picker so the selected skill keeps
    // the larger share: about 440pt of the 860pt minimum, 780pt of the 1200pt ideal.
    static let skillsBrowseListWidth: CGFloat = 380
    static let skillsSheetSides: CGFloat = 22
    static let skillsSearchHeight: CGFloat = 36
    static let skillsSearchTextSize: CGFloat = 14
    static let skillsTopicHeight: CGFloat = 24
    static let skillsResultMinHeight: CGFloat = 54
    static let skillsResultRankWidth: CGFloat = 18
    static let skillsResultInstallsWidth: CGFloat = 84
    static let skillsPreviewNameSize: CGFloat = 18
    static let skillsPreviewHeaderHeight: CGFloat = 34
    static let skillsPreviewLineHeight: CGFloat = 19
    static let skillsPreviewGutter: CGFloat = 34
    static let skillsPreviewFade: CGFloat = 40
    /// The SKILL.md preview's height: Browse's and Add from repo's.
    static let skillsPreviewBrowseHeight: CGFloat = 316
    static let skillsPreviewRepoHeight: CGFloat = 340
    static let skillsPickerRowHeight: CGFloat = 40
    static let skillsPickerNameWidth: CGFloat = 150
    static let skillsSheetTextSize: CGFloat = 13
    static let skillsPreviewNameLine: CGFloat = 24
    static let skillsSubtitleWidth: CGFloat = 620
    static let skillsFieldRadius: CGFloat = 10
    static let skillsFilterGap: CGFloat = 14
    static let skillsFilterRule: CGFloat = 16
    static let skillsTopicPadding: CGFloat = 9
    static let skillsRowLeading: CGFloat = 14
    static let skillsRowTrailing: CGFloat = 16
    static let skillsDetailGap: CGFloat = 16
    static let skillsActionGap: CGFloat = 18
    static let skillsSummaryLine: CGFloat = 20.0 / 13
    static let skillsEmptyLift: CGFloat = 80
    static let skillsRepoFieldTextSize: CGFloat = 13

    // Settings ▸ MCP servers (SettingsMCP).
    /// The filter field in a Settings list card's first row.
    static let settingsFilterWidth: CGFloat = 200
    static let mcpCardRadius: CGFloat = 10
    static let mcpNoteSize: CGFloat = 12
    static let mcpPathSize: CGFloat = 11
    // The Add server sheet (SettingsMCPAdd, SettingsMCPLocal): 720pt wide (760 for Local),
    // 22pt sides, 34pt fields at radius 7, a 60pt footer.
    static let mcpSheetWidth: CGFloat = 540
    static let mcpSheetLocalWidth: CGFloat = 540
    static let mcpSheetMinHeight: CGFloat = 420
    static let mcpSheetSides: CGFloat = 22
    static let mcpSheetTextSize: CGFloat = 12.5
    static let mcpSheetFieldHeight: CGFloat = 32
    static let mcpSheetFieldRadius: CGFloat = 8
    static let mcpSheetNameWidth: CGFloat = 200
    static let mcpSheetEnvKeyWidth: CGFloat = 250
    static let mcpSheetHostNameWidth: CGFloat = 80
    static let mcpSheetJSONHeight: CGFloat = 260
    static let mcpToolsSheetWidth: CGFloat = 460
    static let mcpToolsSheetHeight: CGFloat = 520

    /// An experiment's card: a 36pt tile holding an 18pt glyph, the name in Geist 14/600 beside a
    /// mono 10.5 tag 18pt tall, and a 12.5/1.5 description at most 620pt wide.
    static let experimentTileSize: CGFloat = 36
    static let experimentGlyphSize: CGFloat = 18
    static let experimentNameSize: CGFloat = 14
    static let experimentTagSize: CGFloat = 10.5
    static let experimentTagHeight: CGFloat = 18
    static let experimentDescriptionSize: CGFloat = 12.5
    static let experimentDescriptionLineHeight: CGFloat = 1.5
    static let experimentDescriptionWidth: CGFloat = 620
    /// Its options: rows whose content is at least 48pt (68 with their padding), a 13/500 title over a 12/1.45 note, checkboxes 14pt apart.
    static let experimentOptionMinHeight: CGFloat = 48
    static let experimentOptionTitleSize: CGFloat = 13
    static let experimentOptionNoteSize: CGFloat = 12
    static let experimentOptionNoteLineHeight: CGFloat = 1.45
    static let experimentCheckboxSpacing: CGFloat = 14
    /// A suggestion: a 13pt source glyph, the name in 12.5/600, where and when in 12, a 24pt
    /// target chip in Geist 11.5 with 11pt glyphs and a 9pt chevron, the line in mono 12.5/1.5, the
    /// reason in 12/1.45.
    static let suggestionGlyphSize: CGFloat = 13
    static let suggestionNameSize: CGFloat = 12.5
    static let suggestionOriginSize: CGFloat = 12
    static let suggestionTargetHeight: CGFloat = 24
    static let suggestionTargetSize: CGFloat = 11.5
    static let suggestionTargetGlyphSize: CGFloat = 11
    static let suggestionChevronSize: CGFloat = 9
    static let suggestionLineSize: CGFloat = 12.5
    static let suggestionLineHeight: CGFloat = 1.5
    static let suggestionReasonSize: CGFloat = 12
    static let suggestionReasonLineHeight: CGFloat = 1.45

    // Sheets
    static let renameSheetWidth: CGFloat = 420
    static let confirmSheetWideWidth: CGFloat = 520
    static let newWorktreeSheetWidth: CGFloat = 480
    /// How long a sign-in sheet opened from /login or an agent's card stays once it lands.
    /// The device code's Copy and Open links: 20pt apart.
    static let signInCodeActionGap: CGFloat = 20
    static let signInAutoCloseDelay: Duration = .milliseconds(1200)
    /// The review's Commit… sheet, and the most its file list grows before it scrolls.
    static let commitSheetWidth: CGFloat = 520
    /// The thread's branch card (the boards' `.bk` in its 340pt `.bcol`): its width and its rows' side inset.
    static let branchCardWidth: CGFloat = 324
    static let branchCardInset: CGFloat = 14
    /// The base row's branch in mono 12.5; the "asked you" dot.
    static let branchCardCodeSize: CGFloat = 12.5
    static let branchCardDot: CGFloat = 7
    /// The branch card's sheets (GXBranchCommit, GXBranchConflict): Commit…, Update from the base, New and Rename branch.
    static let branchSheetWidth: CGFloat = SHCardSheetMetrics.width
    static let branchCommitSheetWidth: CGFloat = SHCardSheetMetrics.width
    /// The Branch picker (GXBranchPicker): 330pt, and how tall its list grows before it scrolls. It opens under the card's
    /// branch row, which is this tall.
    static let branchPickerWidth: CGFloat = 330
    static let branchPickerListMaxHeight: CGFloat = 300
    /// The menu behind a remote thread's "on mini" (GXRemote).
    static let remoteMenuWidth: CGFloat = 280
    static let branchCardHeaderHeight: CGFloat = 44
    /// The card's own column at the thread's right: the card and the 16pt beside it, 8pt under the toolbar.
    static let branchCardColumn: CGFloat = branchCardWidth + SH.Space.xl
    static let branchCardTop: CGFloat = SH.Space.m
    /// The narrowest transcript the docked card leaves; a thinner thread folds the card to one row.
    static let branchCardMinTranscript: CGFloat = 640
    /// A thread this wide docks the whole card in its column, the transcript centered in the rest.
    static let branchCardWideThread: CGFloat = branchCardMinTranscript + branchCardColumn
    static let commitFileListMaxHeight: CGFloat = 232
    static let remoteWorktreeSheetWidth: CGFloat = 620
    /// A remote automation's details and runs.
    static let automationSheetWidth: CGFloat = 560
    static let directoryPickerWidth: CGFloat = 520
    static let directoryListHeight: CGFloat = 208
    static let promptEditorHeight: CGFloat = 96
    /// The tool-output sheet ("… n more lines", Open Output): its minimum and ideal size.
    static let toolOutputMinWidth: CGFloat = 720
    static let toolOutputIdealWidth: CGFloat = 860
    static let toolOutputMinHeight: CGFloat = 480
    static let toolOutputIdealHeight: CGFloat = 620
    /// Settings ▸ Experiments ▸ Dictation (DictationSettingsDownloading): Parakeet's progress bar under its name, and the
    /// vocabulary's sheet and how tall its list grows before it scrolls.
    static let dictationProgressWidth: CGFloat = 220
    static let dictationWordsSheetWidth: CGFloat = 420
    static let dictationWordsListHeight: CGFloat = 240
}
