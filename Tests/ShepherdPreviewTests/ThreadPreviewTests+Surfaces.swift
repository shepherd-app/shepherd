import Testing

/// Every ThreadPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension ThreadPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case threadBoardShown
        case threadBoardEdited
        case threadBoardEditedOpen
        case threadBoardStale
        case threadBoardPane
        case threadBoardDraft
        case threadBoardChange
        case threadBoardChangePane
        case anOlderHostsFlagAloneSaysOnlyThatSomethingIsClipped
        case composerCommandTokens
        case contextDetails
        case contextAlmostFull
        case contextCompacted
        case contextComponents
        case contextTouch
        case compactionLines
        case designChatLongRows
        case threadExpanded
        case threadHookRows
        case threadHookRunning
        case threadHookProposal
        case threadHookAsk
        case threadHookComposerGlyph
        case composerMenus
        case redesignedComposerInThread
        case projectTaskReferences
        case projectTaskReferencesNarrow
        case orchestratorQuestion
        case questionPicturesPicking
        case questionPicturesCloser
        case questionPicturesCloserTall
        case questionPicturesStates
        case questionPicturesFullScreen
        case threadQuestionAnswered
        case threadQuestionAnsweredHovered
        case questionRecordStates
        case queueStack
        case queueSteer
        case queueEdit
        case queueStates
        case queueSteerAtRest
        case threadQueue
        case referencePasted
        case referenceAtDesigns
        case referenceAtPages
        case referenceAtPageSearch
        case referenceAtPageLongName
        case referenceWithPageAndBoardAttached
        case referenceAtElements
        case referenceAtSearch
        case referenceAtLoading
        case referenceAtFailed
        case referenceAtNoDesigns
        case referenceAtNothingMatches
        case referenceSentThread
        case referenceChipHover
        case referenceChipHoverAtTheTop
        case referenceChipUpdated
        case referenceAgentRead
        case responseLiveWaiting
        case responseLiveParkedForUpdate
        case backgroundTasks
        case backgroundTaskOutput
        case responseLiveThinking
        case responseLiveGenerating
        case responseLiveRetrying
        case responseThinkingSummary
        case threadRichTable
        case threadRichTableNarrow
        case threadRichStructure
        case threadRichWide
        case proseRichParts
        case composerSkillChip
        case composerDraftHeights
        case steerChoices
        case refusedAndLabelledSubagentStarts
        case threadLinkChips
        case threadLinkPeek
        case threadLinkPeekEdge
        case threadLinkPeekFooter
        case threadLinkPeekAsking
        case threadLinkMention
        case threadLinkBubble
        case threadLinkBubblePeek
        case threadHistoryLayoutMatrix
        case threadActivityIdle
        case threadTurnHovered
        case threadFindBar
        case threadJumpPill
        case threadActivityLong
        case threadActivityRunning
        case threadActivityWriting
        case threadActivityWritingBare
        case threadActivityThinking
        case threadActivityBetweenTools
        case threadThinkingUnshared
        case threadThinkingMarkdown
        case threadStartingQuiet
        case threadStartingWithItsPrompt
        case threadStarting
        case threadStartupQuestion
        case threadStartupTimeout
        case threadStartingSend
        case threadRestoring
        case threadStartingAgain
        case threadNotSignedIn
        case threadCannotStartExtension
        case threadCannotStartResumedAsNew
        case threadCannotStartRemote
        case threadCannotStartNoHarness
        case threadFirstStart
        case threadStoppedUnexpectedly
        case threadStoppedUnexpectedlyRemote
        case threadStoppedMidTurn
        case threadActivityFailed
        case threadActivityMCP
        case threadActivityDeferredTools
        case threadActivityDesign
        case threadError
        case threadErrorDetails
        case threadErrorRetrying
        case threadAccountSwitched
        case threadRetryLatestFailed
        case threadRetryOlderTurn
        case turnErrors
        case threadActivityStopped
        case threadActivityHeadlines
        case activityHeadlinesLines
        case activityHeadlinesNarrow
        case activityLineStates
        case threadParts
        case questionStates
        case questionBoardCards
        case questionKinds
        case questionSeveral
        case composerStates
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .threadBoardShown: try await threadBoardShown()
        case .threadBoardEdited: try await threadBoardEdited()
        case .threadBoardEditedOpen: try await threadBoardEditedOpen()
        case .threadBoardStale: try await threadBoardStale()
        case .threadBoardPane: try await threadBoardPane()
        case .threadBoardDraft: try await threadBoardDraft()
        case .threadBoardChange: try await threadBoardChange()
        case .threadBoardChangePane: try await threadBoardChangePane()
        case .anOlderHostsFlagAloneSaysOnlyThatSomethingIsClipped: try await anOlderHostsFlagAloneSaysOnlyThatSomethingIsClipped()
        case .composerCommandTokens: try await composerCommandTokens()
        case .contextDetails: try await contextDetails()
        case .contextAlmostFull: try await contextAlmostFull()
        case .contextCompacted: try await contextCompacted()
        case .contextComponents: try await contextComponents()
        case .contextTouch: try await contextTouch()
        case .compactionLines: try await compactionLines()
        case .designChatLongRows: try await designChatLongRows()
        case .threadExpanded: try await threadExpanded()
        case .threadHookRows: try await threadHookRows()
        case .threadHookRunning: try await threadHookRunning()
        case .threadHookProposal: try await threadHookProposal()
        case .threadHookAsk: try await threadHookAsk()
        case .threadHookComposerGlyph: try await threadHookComposerGlyph()
        case .composerMenus: try await composerMenus()
        case .redesignedComposerInThread: try await redesignedComposerInThread()
        case .projectTaskReferences: try await projectTaskReferences()
        case .projectTaskReferencesNarrow: try await projectTaskReferencesNarrow()
        case .orchestratorQuestion: try await orchestratorQuestion()
        case .questionPicturesPicking: try await questionPicturesPicking()
        case .questionPicturesCloser: try await questionPicturesCloser()
        case .questionPicturesCloserTall: try await questionPicturesCloserTall()
        case .questionPicturesStates: try await questionPicturesStates()
        case .questionPicturesFullScreen: try await questionPicturesFullScreen()
        case .threadQuestionAnswered: try await threadQuestionAnswered()
        case .threadQuestionAnsweredHovered: try await threadQuestionAnsweredHovered()
        case .questionRecordStates: try await questionRecordStates()
        case .queueStack: try await queueStack()
        case .queueSteer: try await queueSteer()
        case .queueEdit: try await queueEdit()
        case .queueStates: try await queueStates()
        case .queueSteerAtRest: try await queueSteerAtRest()
        case .threadQueue: try await threadQueue()
        case .referencePasted: try await referencePasted()
        case .referenceAtDesigns: try await referenceAtDesigns()
        case .referenceAtPages: try await referenceAtPages()
        case .referenceAtPageSearch: try await referenceAtPageSearch()
        case .referenceAtPageLongName: try await referenceAtPageLongName()
        case .referenceWithPageAndBoardAttached: try await referenceWithPageAndBoardAttached()
        case .referenceAtElements: try await referenceAtElements()
        case .referenceAtSearch: try await referenceAtSearch()
        case .referenceAtLoading: try await referenceAtLoading()
        case .referenceAtFailed: try await referenceAtFailed()
        case .referenceAtNoDesigns: try await referenceAtNoDesigns()
        case .referenceAtNothingMatches: try await referenceAtNothingMatches()
        case .referenceSentThread: try await referenceSentThread()
        case .referenceChipHover: try await referenceChipHover()
        case .referenceChipHoverAtTheTop: try await referenceChipHoverAtTheTop()
        case .referenceChipUpdated: try await referenceChipUpdated()
        case .referenceAgentRead: try await referenceAgentRead()
        case .responseLiveWaiting: try await responseLiveWaiting()
        case .responseLiveParkedForUpdate: try await responseLiveParkedForUpdate()
        case .backgroundTasks: try await backgroundTasks()
        case .backgroundTaskOutput: try await backgroundTaskOutput()
        case .responseLiveThinking: try await responseLiveThinking()
        case .responseLiveGenerating: try await responseLiveGenerating()
        case .responseLiveRetrying: try await responseLiveRetrying()
        case .responseThinkingSummary: try await responseThinkingSummary()
        case .threadRichTable: try await threadRichTable()
        case .threadRichTableNarrow: try await threadRichTableNarrow()
        case .threadRichStructure: try await threadRichStructure()
        case .threadRichWide: try await threadRichWide()
        case .proseRichParts: try await proseRichParts()
        case .composerSkillChip: try await composerSkillChip()
        case .composerDraftHeights: try await composerDraftHeights()
        case .steerChoices: try await steerChoices()
        case .refusedAndLabelledSubagentStarts: try await refusedAndLabelledSubagentStarts()
        case .threadLinkChips: try await threadLinkChips()
        case .threadLinkPeek: try await threadLinkPeek()
        case .threadLinkPeekEdge: try await threadLinkPeekEdge()
        case .threadLinkPeekFooter: try await threadLinkPeekFooter()
        case .threadLinkPeekAsking: try await threadLinkPeekAsking()
        case .threadLinkMention: try await threadLinkMention()
        case .threadLinkBubble: try await threadLinkBubble()
        case .threadLinkBubblePeek: try await threadLinkBubblePeek()
        case .threadHistoryLayoutMatrix: try await threadHistoryLayoutMatrix()
        case .threadActivityIdle: try await threadActivityIdle()
        case .threadTurnHovered: try await threadTurnHovered()
        case .threadFindBar: try await threadFindBar()
        case .threadJumpPill: try await threadJumpPill()
        case .threadActivityLong: try await threadActivityLong()
        case .threadActivityRunning: try await threadActivityRunning()
        case .threadActivityWriting: try await threadActivityWriting()
        case .threadActivityWritingBare: try await threadActivityWritingBare()
        case .threadActivityThinking: try await threadActivityThinking()
        case .threadActivityBetweenTools: try await threadActivityBetweenTools()
        case .threadThinkingUnshared: try await threadThinkingUnshared()
        case .threadThinkingMarkdown: try await threadThinkingMarkdown()
        case .threadStartingQuiet: try await threadStartingQuiet()
        case .threadStartingWithItsPrompt: try await threadStartingWithItsPrompt()
        case .threadStarting: try await threadStarting()
        case .threadStartupQuestion: try await threadStartupQuestion()
        case .threadStartupTimeout: try await threadStartupTimeout()
        case .threadStartingSend: try await threadStartingSend()
        case .threadRestoring: try await threadRestoring()
        case .threadStartingAgain: try await threadStartingAgain()
        case .threadNotSignedIn: try await threadNotSignedIn()
        case .threadCannotStartExtension: try await threadCannotStartExtension()
        case .threadCannotStartResumedAsNew: try await threadCannotStartResumedAsNew()
        case .threadCannotStartRemote: try await threadCannotStartRemote()
        case .threadCannotStartNoHarness: try await threadCannotStartNoHarness()
        case .threadFirstStart: try await threadFirstStart()
        case .threadStoppedUnexpectedly: try await threadStoppedUnexpectedly()
        case .threadStoppedUnexpectedlyRemote: try await threadStoppedUnexpectedlyRemote()
        case .threadStoppedMidTurn: try await threadStoppedMidTurn()
        case .threadActivityFailed: try await threadActivityFailed()
        case .threadActivityMCP: try await threadActivityMCP()
        case .threadActivityDeferredTools: try await threadActivityDeferredTools()
        case .threadActivityDesign: try await threadActivityDesign()
        case .threadError: try await threadError()
        case .threadErrorDetails: try await threadErrorDetails()
        case .threadErrorRetrying: try await threadErrorRetrying()
        case .threadAccountSwitched: try await threadAccountSwitched()
        case .threadRetryLatestFailed: try await threadRetryLatestFailed()
        case .threadRetryOlderTurn: try await threadRetryOlderTurn()
        case .turnErrors: try await turnErrors()
        case .threadActivityStopped: try await threadActivityStopped()
        case .threadActivityHeadlines: try await threadActivityHeadlines()
        case .activityHeadlinesLines: try await activityHeadlinesLines()
        case .activityHeadlinesNarrow: try await activityHeadlinesNarrow()
        case .activityLineStates: try await activityLineStates()
        case .threadParts: try await threadParts()
        case .questionStates: try await questionStates()
        case .questionBoardCards: try await questionBoardCards()
        case .questionKinds: try await questionKinds()
        case .questionSeveral: try await questionSeveral()
        case .composerStates: try await composerStates()
        }
    }
}
