import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

/// The question dock's presentation: pi's question shaped by the answer it needs, only the
/// affordances pi's dialogs can take, the answer the picks make, and the dock's keys.
@Suite("Question dock")
struct QuestionDockTests {
    static let select = NativeThreadDialog(id: "d1", kind: .select, title: "How should I handle Orbit’s uncommitted edits?",
                                           options: ["Compare first (Recommended)\nDiff the 11 files against master.",
                                                     "Leave Orbit alone\nDeploy from a clean checkout.",
                                                     "Discard the edits"])

    @Test func onlyHostMetadataNamesWorkAndLinksItsThread() {
        var dialog = NativeThreadDialog(id: "fake", kind: .input, title: "W13 · fake lead")
        #expect(NativeQuestionPrompt(dialog: dialog).consultation == nil)
        dialog.consultation = .init(address: .init(work: 3, questionID: .init(), attempt: .init()),
                                    leadID: .init(), workerID: .init(), workTitle: "Layout", surface: .leadDecision)
        #expect(NativeQuestionPrompt(dialog: dialog).consultation == dialog.consultation)
    }

    @Test func queuedDecisionPreservesOriginalAnswersAndPictures() throws {
        let option = "Drop it (Recommended)\nRebuild on unfold."
        var dialog = NativeThreadDialog(id: "q", kind: .input, title: "W14 · Keep the old view?\n\nTradeoffs",
                                        options: [option, "Keep it"], pictures: [.init(option: 1, imageID: "picture")])
        let address = WorkerConsultation.Address(work: 14, questionID: UUID(), attempt: UUID())
        dialog.consultation = .init(address: address, leadID: .init(), workerID: .init(), workTitle: "Duo split", surface: .leadDecision)
        dialog.pendingQuestionCount = 2
        let restored = try JSONDecoder().decode(NativeThreadDialog.self, from: JSONEncoder().encode(dialog))
        let prompt = NativeQuestionPrompt(dialog: restored)
        #expect(prompt.question == "Keep the old view?")
        #expect(prompt.details == "Tradeoffs")
        #expect(prompt.leadDecision == dialog.consultation)
        #expect(prompt.questionCount(visible: 1) == 2)
        #expect(prompt.options.first?.picture?.imageID == "picture")
        #expect(prompt.dialogAnswer(.option(prompt.options[0])) == .input(value: option))
        #expect(prompt.dialogAnswer(.skip) == .cancel)

        dialog.pendingQuestionCount = nil
        dialog.consultation = .init(address: address, leadID: .init(), workerID: .init(), workTitle: "Duo split", surface: .workerOverride)
        let worker = NativeQuestionPrompt(dialog: dialog)
        #expect(worker.leadDecision == nil)
        #expect(worker.question == "W14 · Keep the old view?")
        #expect(worker.questionCount(visible: 1) == 1)
    }

    // MARK: Folded lead decisions

    /// A lead decision folded to one line (the hidden dock, the picture closer's title) keeps its work
    /// number there, where no source row carries it; the expanded headline stays stripped, so the work
    /// is never said twice.
    @Test func aFoldedLeadDecisionKeepsItsWorkNumber() {
        let address = WorkerConsultation.Address(work: 14, questionID: UUID(), attempt: UUID())
        func prompt(_ title: String, pictures: [NativeQuestionPicture]? = nil) -> NativeQuestionPrompt {
            var dialog = NativeThreadDialog(id: "q", kind: .input, title: title, options: ["Keep it", "Drop it"],
                                            placeholder: "Say anything", pictures: pictures)
            dialog.consultation = .init(address: address, leadID: .init(), workerID: .init(),
                                        workTitle: "Duo split", surface: .leadDecision)
            return NativeQuestionPrompt(dialog: dialog)
        }
        let folded = prompt("W14 · Keep the old view?")
        #expect(folded.question == "Keep the old view?")
        #expect(folded.foldedQuestion == "W14 · Keep the old view?")
        let pictured = prompt("W14 · Keep the old view?", pictures: [NativeQuestionPicture(option: 1)])
        #expect(pictured.hasPictures)
        #expect(pictured.foldedQuestion == "W14 · Keep the old view?", "the picture closer's title keeps the work too")
        let bare = prompt("Keep the old view?")
        #expect(bare.question == "Keep the old view?")
        #expect(bare.foldedQuestion == "W14 · Keep the old view?", "the number comes from the work, not the title's text")
        let doubled = prompt("W14 · W14 · Keep the old view?")
        #expect(doubled.foldedQuestion == "W14 · Keep the old view?", "never prefixed twice")
    }

    @Test func foldingChangesNothingWithoutALeadDecision() {
        let ordinary = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "q", kind: .input, title: "Which store?"))
        #expect(ordinary.foldedQuestion == "Which store?")
        var dialog = NativeThreadDialog(id: "q", kind: .input, title: "W14 · Keep the old view?")
        dialog.consultation = .init(address: .init(work: 14, questionID: UUID(), attempt: UUID()),
                                    leadID: .init(), workerID: .init(), workTitle: "Duo split", surface: .workerOverride)
        let worker = NativeQuestionPrompt(dialog: dialog)
        #expect(worker.foldedQuestion == "W14 · Keep the old view?", "a worker question is never stripped, so never re-prefixed")
    }

    // MARK: Several answers

    static func several(_ kind: NativeThreadDialog.Kind = .input, minimum: Int? = nil, maximum: Int? = nil,
                        words: Bool? = true) -> NativeQuestionPrompt {
        NativeQuestionPrompt(dialog: NativeThreadDialog(
            id: "m", kind: kind, title: "Which checks?", options: ["Unit (Recommended)\nFast.", "Lint", "Docs"],
            multiple: NativeQuestionSelection(minimum: minimum, maximum: maximum, allowsText: words)))
    }

    @Test func severalPicksToggleAndAnswerTogetherWithTheWordsBesideThem() {
        let prompt = Self.several()
        #expect(prompt.kind == .choice && prompt.allowsText && prompt.showsAnswer)
        #expect(prompt.selectionHint == "You can pick several" && prompt.notice == prompt.selectionHint)
        #expect(prompt.action(for: .number(2), picks: NativeQuestionPicks(prompt), hidden: false, editing: false) == .toggle(2))
        var picks = NativeQuestionPicks(prompt)
        #expect(picks.several.isEmpty && prompt.answer(picks) == nil, "nothing is preselected, the recommended one neither")
        for number in [1, 3, 2, 3] { picks = prompt.toggled(number, in: picks) }
        #expect(picks.several == [1, 2])
        let both = prompt.answer(picks).flatMap(prompt.dialogAnswer)
        #expect(both == .choices(values: ["Unit (Recommended)\nFast.", "Lint"], text: nil))
        var typed = picks
        typed.text = " and the site "
        typed = NativeQuestionPicks.exclusive(picks, typed)
        #expect(typed.several == [1, 2], "words go beside the picks")
        #expect(prompt.answer(typed).flatMap(prompt.dialogAnswer)
            == .choices(values: ["Unit (Recommended)\nFast.", "Lint"], text: "and the site"))
        typed.several = []
        #expect(prompt.answer(typed).flatMap(prompt.dialogAnswer) == .input(value: "and the site"))
    }

    @Test func theAskersBoundsHoldAndItsLineSaysThem() {
        let bounded = Self.several(.select, minimum: 2, maximum: 2, words: nil)
        #expect(bounded.selectionHint == "Pick 2" && !bounded.allowsText)
        var picks = bounded.toggled(1, in: NativeQuestionPicks(bounded))
        #expect(bounded.answer(picks) == nil, "below the minimum")
        picks = bounded.toggled(3, in: bounded.toggled(2, in: picks))
        #expect(picks.several == [1, 2], "a pick past the maximum does nothing")
        #expect(bounded.answer(picks) != nil)
        #expect(Self.several(maximum: 2).selectionHint == "Pick up to 2")
        #expect(Self.several(minimum: 2).selectionHint == "Pick at least 2")
        #expect(Self.several(minimum: 1, maximum: 3).selectionHint == "You can pick several")
    }

    /// Two short rows are a yes or a no only where one answers.
    @Test func twoShortRowsThatCanBothBePickedStayRows() {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "m", kind: .select, title: "Which?", options: ["A", "B"],
                                                                     multiple: NativeQuestionSelection()))
        #expect(prompt.kind == .choice && prompt.showsAnswer)
    }

    // MARK: Kinds

    @Test(arguments: [
        (NativeThreadDialog(id: "a", kind: .select, title: "Pick", options: ["One\nwhy", "Two"]), NativeQuestionKind.choice),
        (NativeThreadDialog(id: "b", kind: .select, title: "Fix it?", options: ["Yes, fix it", "No"]), .yesNo),
        (NativeThreadDialog(id: "c", kind: .select, title: "Pick", options: ["A", "B", "C"]), .choice),
        (NativeThreadDialog(id: "d", kind: .select, title: "Pick", options: ["Keep the whole branch as it is today", "No"]), .choice),
        (NativeThreadDialog(id: "e", kind: .confirm, title: "Clear session?"), .yesNo),
        (NativeThreadDialog(id: "f", kind: .input, title: "Name?"), .open),
        (NativeThreadDialog(id: "g", kind: .editor, title: "Edit"), .open),
        (NativeThreadDialog(id: "h", kind: .select, title: "Pick", options: []), .open),
    ])
    func eachDialogTakesTheShapeOfTheAnswerItNeeds(dialog: NativeThreadDialog, kind: NativeQuestionKind) {
        #expect(NativeQuestionPrompt(dialog: dialog).kind == kind)
    }

    @Test func aConfirmOffersYesThenNo() {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "c", kind: .confirm, title: "Clear session?", message: "All messages will be lost."))
        #expect(prompt.options.map(\.title) == ["Yes", "No"])
        #expect(prompt.options.map(\.number) == [1, 2])
        #expect(prompt.message == "All messages will be lost.")
        #expect(!prompt.showsAnswer, "a yes or a no answers on click")
    }

    @Test func optionsAreNumberedAndTheRecommendedOneMarkedNeverPicked() {
        let prompt = NativeQuestionPrompt(dialog: Self.select)
        #expect(prompt.options.map(\.number) == [1, 2, 3])
        #expect(prompt.options.map(\.recommended) == [true, false, false])
        #expect(prompt.options[0].title == "Compare first")
        #expect(prompt.options[0].detail == "Diff the 11 files against master.")
        #expect(NativeQuestionPicks(prompt).picked == nil)
        #expect(prompt.answer(NativeQuestionPicks(prompt)) == nil, "Answer waits for a pick")
    }

    /// AskPics: ask_user's options as Shepherd normalizes them (the name over its description, "(Recommended)" on the
    /// recommended one) each take their picture; the answer is the option as offered, which the tool turns back into its name.
    @Test func picturesLandOnTheirOptionsWithNamesDescriptionsAndTheRecommendedOne() {
        let dialog = NativeThreadDialog(id: "pics", kind: .input, title: "How should the composer show dictation?",
                                        options: ["Words in the box (Recommended)\nThey appear in the message as you talk",
                                                  "Floating pill\nThey wait in a pill until you let go", "Talk mode"],
                                        placeholder: "Say anything", pictures: [
                                            NativeQuestionPicture(option: 1, design: "d-1", board: "A.dc.html", imageID: "q:pics|0|x", width: 10, height: 5),
                                            NativeQuestionPicture(option: 2, design: "d-1", board: "B.dc.html"),
                                            NativeQuestionPicture(option: 9),
                                        ])
        let prompt = NativeQuestionPrompt(dialog: dialog)
        #expect(prompt.kind == .choice && prompt.allowsText && prompt.hasPictures)
        #expect(prompt.options.map(\.title) == ["Words in the box", "Floating pill", "Talk mode"])
        #expect(prompt.options.map(\.detail) == ["They appear in the message as you talk", "They wait in a pill until you let go", nil])
        #expect(prompt.options.map(\.recommended) == [true, false, false])
        #expect(prompt.options.map(\.picture?.board) == ["A.dc.html", "B.dc.html", nil], "a picture for no option is dropped")
        #expect(prompt.options[0].picture?.image?.id == "q:pics|0|x" && prompt.options[1].picture?.image == nil)
        #expect(prompt.dialogAnswer(.option(prompt.options[1])) == .input(value: "Floating pill\nThey wait in a pill until you let go"))
        // Two short options with pictures are still cards to pick from, never a yes or a no.
        let two = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "two", kind: .input, title: "Which?", options: ["A", "B"],
                                                                  placeholder: "Say anything", pictures: [NativeQuestionPicture(option: 1)]))
        #expect(two.kind == .choice && two.hasPictures)
        #expect(!NativeQuestionPrompt(dialog: Self.select).hasPictures)
    }

    /// AskPics, AskPicsPhone: a question with pictures arrives with its recommended option picked, so Answer is ready;
    /// one with no recommended option, and every question without pictures, arrives with nothing picked.
    @Test func aPictureQuestionArrivesWithItsRecommendedOptionPicked() {
        let options = ["Words in the box\nThey appear as you talk", "Floating pill (Recommended)\nThey wait in a pill"]
        let pictured = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "p", kind: .input, title: "Which?", options: options,
                                                                       placeholder: "Say anything", pictures: [NativeQuestionPicture(option: 1)]))
        let picks = NativeQuestionPicks(pictured)
        #expect(picks.picked == 2 && picks.text.isEmpty)
        #expect(pictured.answer(picks) == .option(pictured.options[1]))
        let none = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "n", kind: .input, title: "Which?", options: ["A", "B", "C"],
                                                                   placeholder: "Say anything", pictures: [NativeQuestionPicture(option: 1)]))
        #expect(NativeQuestionPicks(none).picked == nil)
        let plain = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "q", kind: .input, title: "Which?", options: options, placeholder: "Say anything"))
        #expect(NativeQuestionPicks(plain).picked == nil, "a question without pictures is never preselected")
        #expect(NativeQuestionPicks(NativeQuestionPrompt(dialog: Self.select)).picked == nil)
    }

    /// Every picture failed and the host sent the question again without them: the recommended option it opened with is no
    /// longer picked (a list is never preselected), but a pick the person made, or a question still with pictures, keeps it.
    @Test func aQuestionThatLosesItsPicturesDropsTheOpeningPickButNotThePersons() {
        let options = ["Words in the box (Recommended)\nThey appear as you talk", "Floating pill\nThey wait in a pill"]
        func dialog(_ pictures: [NativeQuestionPicture]?) -> NativeQuestionPrompt {
            NativeQuestionPrompt(dialog: NativeThreadDialog(id: "p", kind: .input, title: "Which?", options: options,
                                                            placeholder: "Say anything", pictures: pictures))
        }
        let opened = dialog([NativeQuestionPicture(option: 1), NativeQuestionPicture(option: 2)])
        let picks = NativeQuestionPicks(opened)
        #expect(picks.picked == 1)
        let failed = dialog(nil)
        #expect(NativeQuestionPicks.settling(picks, preselected: 1, prompt: failed).picked == nil)
        #expect(failed.answer(NativeQuestionPicks.settling(picks, preselected: 1, prompt: failed)) == nil, "Answer waits for a pick again")
        #expect(NativeQuestionPicks.settling(picks, preselected: nil, prompt: failed).picked == 1, "the person picked it themselves")
        #expect(NativeQuestionPicks.settling(NativeQuestionPicks(picked: 2), preselected: 1, prompt: failed).picked == 2)
        #expect(NativeQuestionPicks.settling(picks, preselected: 1, prompt: dialog([NativeQuestionPicture(option: 2)])).picked == 1,
                "one picture still drawn: still a picture question")
        let typed = NativeQuestionPicks(picked: 1, text: "")
        #expect(NativeQuestionPicks.settling(typed, preselected: 1, prompt: failed).text.isEmpty)
    }

    /// QuestionAnswered: a picked option is kept in the thread's record as its name, as a select's is shown, never as the
    /// text the dock offered it as; the person's own words are kept as typed.
    @Test func aPickedOptionIsRecordedAsItsNameAndTypedWordsAsTyped() {
        let offered = "Words in the box (Recommended)\nthey appear in the message as you talk"
        let dialog = NativeThreadDialog(id: "pics", kind: .input, title: "How should the composer show dictation?",
                                        options: [offered, "Floating pill"], placeholder: "Say anything",
                                        pictures: [NativeQuestionPicture(option: 1)])
        #expect(NativeQuestionOption.recorded(offered, for: dialog) == "Words in the box")
        #expect(NativeQuestionOption.recorded("Floating pill", for: dialog) == "Floating pill")
        #expect(NativeQuestionOption.recorded("Words in the box (Recommended)", for: dialog) == "Words in the box (Recommended)",
                "typed words that only look like an option are kept as typed")
        #expect(NativeQuestionOption.recorded("something with a waveform", for: dialog) == "something with a waveform")
        // The bubble then shows the name.
        let record = NativeQuestionRecord(kind: .input, question: dialog.title, answer: NativeQuestionOption.recorded(offered, for: dialog),
                                          outcome: .answered, askedAt: 0)
        #expect(NativeQuestionRecordRow(entryID: "q:pics", record: record, endedAt: 1).text == "Words in the box")
    }

    /// A description an agent wrote after its option's colon reads as a sentence on a card; without pictures, as written.
    @Test func aPictureOptionsDescriptionStartsWithACapital() {
        let options = ["Words in the box\nthey appear in the message as you talk", "Floating pill\n`npm` waits"]
        let pictured = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "p", kind: .input, title: "Which?", options: options,
                                                                       placeholder: "Say anything", pictures: [NativeQuestionPicture(option: 1)]))
        #expect(pictured.options.map(\.detail) == ["They appear in the message as you talk", "`npm` waits"])
        let plain = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "q", kind: .input, title: "Which?", options: options, placeholder: "Say anything"))
        #expect(plain.options.first?.detail == "they appear in the message as you talk")
    }

    /// Agents write paragraphs: the first is the headline, on one line; the rest folds under it.
    @Test func theTitlesFirstParagraphIsTheQuestionAndTheRestItsDetails() {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(
            id: "p", kind: .input, title: "Q2: ordinary threads\nor throwaway ones?\n \nToday a run is ephemeral.\n\nMy recommendation: persist.\n"))
        #expect(prompt.question == "Q2: ordinary threads or throwaway ones?")
        #expect(prompt.details == "Today a run is ephemeral.\n\nMy recommendation: persist.")
        #expect(NativeQuestionPrompt(dialog: NativeThreadDialog(id: "q", kind: .confirm, title: "Clear?\n\n  ")).details == nil)
        #expect(NativeQuestionPrompt(dialog: Self.select).details == nil)
    }

    /// Skip answers no question: every dialog hears it was cancelled.
    @Test(arguments: [NativeThreadDialog.Kind.select, .confirm, .input, .editor])
    func skipCancelsTheDialog(kind: NativeThreadDialog.Kind) {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "s", kind: kind, title: "Q", options: ["A", "B", "C"]))
        #expect(prompt.dialogAnswer(.skip) == .cancel)
    }

    @Test func anOpenQuestionStartsWithWhatTheAskerPutInItsField() {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "e", kind: .editor, title: "Edit the message", prefill: "fix: typo"))
        #expect(NativeQuestionPicks(prompt).text == "fix: typo")
        #expect(prompt.multiline)
        #expect(prompt.showsAnswer)
    }

    // MARK: Honest affordances

    /// pi's select returns one of its options, confirm a bool, input and editor a string: the dock
    /// draws a pick or a field and nothing beside it, so a pick is only ever one of the options.
    @Test(arguments: [
        (NativeThreadDialog.Kind.select, 4), (.confirm, 3), (.input, 1), (.editor, 1),
    ])
    func aNumberPastTheOptionsIsNoPick(kind: NativeThreadDialog.Kind, past: Int) {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "d", kind: kind, title: "Q", options: kind == .select ? ["A", "B", "C"] : nil))
        #expect(prompt.answer(NativeQuestionPicks(picked: past)) == nil)
        #expect(prompt.action(for: .number(past), picks: NativeQuestionPicks(), hidden: false, editing: false) == .pass)
    }

    // MARK: Answers

    @Test func aSelectAnswersWithTheOptionExactlyAsOffered() throws {
        let prompt = NativeQuestionPrompt(dialog: Self.select)
        let answer = try #require(prompt.answer(NativeQuestionPicks(picked: 1)))
        #expect(prompt.dialogAnswer(answer) == .select(value: Self.select.options![0]))
    }

    @Test(arguments: [(1, true), (2, false)])
    func aConfirmAnswersYesOrNo(picked: Int, value: Bool) throws {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "c", kind: .confirm, title: "Clear?"))
        let answer = try #require(prompt.answer(NativeQuestionPicks(picked: picked)))
        #expect(prompt.dialogAnswer(answer) == .confirm(value: value))
    }

    @Test(arguments: [
        (NativeThreadDialog.Kind.input, "  main  ", NativeDialogAnswer?.some(.input(value: "main"))),
        (.input, "   ", nil),
        (.editor, "line one\nline two\n", .editor(value: "line one\nline two\n")),
        (.editor, "\n", nil),
    ])
    func anOpenQuestionAnswersWithItsText(kind: NativeThreadDialog.Kind, text: String, expected: NativeDialogAnswer?) {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "o", kind: kind, title: "Q"))
        #expect(prompt.answer(NativeQuestionPicks(text: text)).flatMap(prompt.dialogAnswer) == expected)
    }

    // MARK: An input that offers choices (project_question)

    static let choiceInput = NativeThreadDialog(id: "ci", kind: .input, title: "Which store?", options: ["Use SQLite", "Use Postgres"],
                                                message: "1. Use SQLite\n2. Use Postgres", placeholder: "Say anything")

    @Test func anInputWithChoicesIsAChoiceWithAFieldAndNoFakeOption() {
        let prompt = NativeQuestionPrompt(dialog: Self.choiceInput)
        #expect(prompt.kind == .choice && prompt.allowsText && prompt.showsAnswer)
        #expect(prompt.options.map(\.title) == ["Use SQLite", "Use Postgres"], "Say anything is the field, never an option")
        #expect(prompt.placeholder == "Say anything")
        #expect(prompt.message == nil, "the offered buttons replace the older clients' text hints")
        var contextual = Self.choiceInput
        contextual.message = "Keep the existing migration compatible."
        #expect(NativeQuestionPrompt(dialog: contextual).message == contextual.message, "preserve an asker's real context")
        #expect(!NativeQuestionPrompt(dialog: Self.select).allowsText, "an ordinary select takes only its options")
        #expect(!NativeQuestionPrompt(dialog: NativeThreadDialog(id: "i", kind: .input, title: "Name?")).allowsText)
    }

    @Test func anInputsChoiceAndWordsBothAnswerItsInputAndWhitespaceAnswersNothing() throws {
        let prompt = NativeQuestionPrompt(dialog: Self.choiceInput)
        #expect(prompt.answer(NativeQuestionPicks(picked: 2)).flatMap(prompt.dialogAnswer) == .input(value: "Use Postgres"))
        #expect(prompt.answer(NativeQuestionPicks(text: "  a preview DB  ")).flatMap(prompt.dialogAnswer) == .input(value: "a preview DB"))
        #expect(prompt.answer(NativeQuestionPicks(text: "   ")) == nil)
        #expect(prompt.answer(NativeQuestionPicks(picked: 1, text: "mine")).flatMap(prompt.dialogAnswer) == .input(value: "mine"))
        // An ordinary select never answers with words.
        let select = NativeQuestionPrompt(dialog: Self.select)
        #expect(select.dialogAnswer(.words("anything")) == nil)
        #expect(select.answer(NativeQuestionPicks(text: "anything")) == nil)
    }

    @Test func typingDropsThePickAndPickingEmptiesTheField() {
        let typed = NativeQuestionPicks.exclusive(NativeQuestionPicks(picked: 1), NativeQuestionPicks(picked: 1, text: "m"))
        #expect(typed == NativeQuestionPicks(text: "m"))
        let blank = NativeQuestionPicks.exclusive(NativeQuestionPicks(picked: 1), NativeQuestionPicks(picked: 1, text: " "))
        #expect(blank.picked == 1, "whitespace alone keeps the pick")
        let picked = NativeQuestionPicks.exclusive(NativeQuestionPicks(text: "mine"), NativeQuestionPicks(picked: 2, text: "mine"))
        #expect(picked == NativeQuestionPicks(picked: 2))
    }

    @Test func anInputsChoiceKeysPickOutsideTheFieldAndTypeInIt() {
        let prompt = NativeQuestionPrompt(dialog: Self.choiceInput)
        #expect(prompt.action(for: .number(2), picks: NativeQuestionPicks(), hidden: false, editing: false) == .pick(2))
        #expect(prompt.action(for: .number(2), picks: NativeQuestionPicks(), hidden: false, editing: true) == .pass)
        #expect(prompt.action(for: .number(3), picks: NativeQuestionPicks(), hidden: false, editing: false) == .type, "the number after the options goes to the field")
        #expect(prompt.action(for: .answer, picks: NativeQuestionPicks(text: "mine"), hidden: false, editing: true) == .answer)
    }

    @Test(arguments: ["external-editor", "payload-limit"])
    func aQuestionThatCannotBeAnsweredHereSaysWhyAndTakesNoAnswer(reason: String) {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "x", kind: .select, title: "Q", options: ["A", "B", "C"], unavailable: reason))
        #expect(prompt.blocked != nil)
        #expect(prompt.answer(NativeQuestionPicks(picked: 1)) == nil)
        #expect(prompt.action(for: .number(1), picks: NativeQuestionPicks(), hidden: false, editing: false) == .pass)
    }

    @Test func aTimeoutIsSaid() {
        #expect(NativeQuestionPrompt(dialog: NativeThreadDialog(id: "t", kind: .confirm, title: "Q", timeout: 60_000)).mayTimeOut)
        #expect(!NativeQuestionPrompt(dialog: NativeThreadDialog(id: "t", kind: .confirm, title: "Q")).mayTimeOut)
    }

    // MARK: Keys

    static let choice = NativeQuestionPrompt(dialog: select)
    static let yesNo = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "c", kind: .confirm, title: "Clear?"))
    static let open = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "i", kind: .input, title: "Name?"))

    @Test(arguments: [
        // Numbers pick; past the options they are not the dock's.
        (choice, NativeQuestionKey.number(2), NativeQuestionPicks(), false, false, NativeQuestionKeyAction.pick(2)),
        (choice, .number(4), NativeQuestionPicks(), false, false, .pass),
        // A yes or a no answers as it is picked.
        (yesNo, .number(1), NativeQuestionPicks(), false, false, .pickAndAnswer(1)),
        // In a field, numbers type.
        (open, .number(1), NativeQuestionPicks(), false, true, .pass),
        // ↩ answers once there is an answer, from a field too.
        (choice, .answer, NativeQuestionPicks(), false, false, .pass),
        (choice, .answer, NativeQuestionPicks(picked: 1), false, false, .answer),
        (open, .answer, NativeQuestionPicks(text: "main"), false, true, .answer),
        (open, .answer, NativeQuestionPicks(), false, true, .pass),
        // Esc hides, from a field too, and shows again.
        (choice, .escape, NativeQuestionPicks(), false, false, .hide),
        (open, .escape, NativeQuestionPicks(), false, true, .hide),
        (choice, .escape, NativeQuestionPicks(), true, false, .show),
        // Hidden, only Esc is the dock's.
        (choice, .number(1), NativeQuestionPicks(), true, false, .pass),
        (choice, .answer, NativeQuestionPicks(picked: 1), true, false, .pass),
    ])
    func theDocksKeys(prompt: NativeQuestionPrompt, key: NativeQuestionKey, picks: NativeQuestionPicks, hidden: Bool, editing: Bool,
                      action: NativeQuestionKeyAction) {
        #expect(prompt.action(for: key, picks: picks, hidden: hidden, editing: editing) == action)
    }

    @Test func aHostThatTakesNoAnswersLeavesOnlyHiding() {
        let picks = NativeQuestionPicks(picked: 1)
        #expect(Self.choice.action(for: .number(1), picks: picks, hidden: false, editing: false, enabled: false) == .pass)
        #expect(Self.choice.action(for: .answer, picks: picks, hidden: false, editing: false, enabled: false) == .pass)
        #expect(Self.choice.action(for: .escape, picks: picks, hidden: false, editing: false, enabled: false) == .hide)
    }
}
