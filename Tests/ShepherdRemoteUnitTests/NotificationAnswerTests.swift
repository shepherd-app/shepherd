import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

/// An answer from a Mac's banner or a phone's push goes to the question it was asked under, or nowhere.
@Suite("Notification answers")
struct NotificationAnswerTests {
    private typealias Refusal = NotificationAnswer.Refusal
    private static let key = NativeThreadDialog(id: "d1", kind: .select, title: "Which key?", options: ["order_id", "payment_id"])
    private static let name = NativeThreadDialog(id: "d2", kind: .input, title: "Which key?")

    private func answer(_ given: NotificationAnswer.Given, to asked: NotificationAnswer.Asked,
                        among dialogs: [NativeThreadDialog]) throws -> (dialog: String, answer: NativeDialogAnswer) {
        let thread = NativeThreadSnapshot(piSessionID: "s1", generation: "g1", revision: 1, running: true, supportedActions: [],
                                          dialogsSupported: true, dialogs: dialogs, messages: [], provisional: [], clipped: false)
        guard case .answer("s1", "g1", _, let dialog, let answer) = try NotificationAnswer.request(given, to: asked, in: thread) else {
            throw Refusal.unanswerable
        }
        return (dialog, answer)
    }

    @Test(arguments: [
        (key, .option(2), .select(value: "payment_id")),
        (key, .words(" Payment_ID "), .select(value: "payment_id")),
        (NativeThreadDialog(id: "d", kind: .confirm, title: "Go?"), .option(2), .confirm(value: false)),
        (NativeThreadDialog(id: "d", kind: .confirm, title: "Go?"), .words("yes"), .confirm(value: true)),
        (name, .words("  shepherd "), .input(value: "shepherd")),
        (NativeThreadDialog(id: "d", kind: .editor, title: "Message?"), .words("  fix: typo\n"), .editor(value: "  fix: typo\n")),
    ] as [(NativeThreadDialog, NotificationAnswer.Given, NativeDialogAnswer)])
    func anOptionOrWordsAnswerTheDialog(dialog: NativeThreadDialog, given: NotificationAnswer.Given, expected: NativeDialogAnswer) throws {
        #expect(try answer(given, to: .dialog(dialog.id), among: [dialog]).answer == expected)
    }

    @Test(arguments: [
        (key, .option(9)), (key, .words("customer_id")), (key, .words("  ")),
        (NativeThreadDialog(id: "d", kind: .input, title: "Name?", unavailable: "external-editor"), .words("x")),
    ] as [(NativeThreadDialog, NotificationAnswer.Given)])
    func anAnswerTheQuestionCannotTakeIsNotSent(dialog: NativeThreadDialog, given: NotificationAnswer.Given) {
        #expect(throws: Refusal.unanswerable) { try answer(given, to: .dialog(dialog.id), among: [dialog]) }
    }

    /// Several questions wait at once, or another took the first's place: only the one asked is answered.
    @Test func theQuestionsIDDecides() throws {
        #expect(try answer(.words("order_id"), to: .dialog("d2"), among: [Self.key, Self.name]).dialog == "d2")
        #expect(throws: Refusal.answered) { try answer(.words("order_id"), to: .dialog("d1"), among: [Self.name]) }
        #expect(throws: Refusal.answered) { try answer(.words("order_id"), to: .dialog("d1"), among: []) }
    }

    /// The push's own id finds the question, not a later one in the same words or the same dialog id of another launch.
    @Test func aPushsIDNamesItsQuestion() throws {
        let id = NotificationAnswer.eventID(generation: "g1", dialog: "d2")
        #expect(NotificationAnswer.namesQuestion(id) && !NotificationAnswer.namesQuestion(UUID()))
        #expect(try answer(.words("main"), to: .push(id), among: [Self.key, Self.name]).dialog == "d2")
        #expect(throws: Refusal.answered) { try answer(.words("main"), to: .push(id), among: [Self.key]) }
        let earlier = NotificationAnswer.eventID(generation: "g0", dialog: "d2")
        #expect(throws: Refusal.answered) { try answer(.words("main"), to: .push(earlier), among: [Self.name]) }
    }

    /// A notification shows a hook's name, not its whole command, so it can't agree to one.
    @Test(arguments: [
        NativeThreadDialog(id: "h", kind: .select, title: NativeHookProposal.marker + "\n{", options: [NativeHookProposal.addToMac, NativeHookProposal.notNow]),
        NativeThreadDialog(id: "h", kind: .select, title: NativeHookAsk.title, options: [NativeHookAsk.deny, NativeHookAsk.allow]),
    ])
    func aHooksConsentIsNeverAnsweredFromANotification(dialog: NativeThreadDialog) throws {
        for given in [NotificationAnswer.Given.option(1), .option(2), .words(NativeHookProposal.addToMac)] {
            #expect(throws: Refusal.unanswerable) { try answer(given, to: .dialog("h"), among: [dialog]) }
        }
        #expect(try answer(.option(1), to: .dialog("d1"), among: [dialog, Self.key]).dialog == "d1", "another question still takes its answer")
    }

    /// The host leaves out dialogs that don't fit a snapshot, and one that isn't there could be a hook's.
    @Test func aQuestionTheSnapshotLeftOutIsNotAnsweredUnseen() throws {
        let thread = NativeThreadSnapshot(piSessionID: "s1", generation: "g1", revision: 1, running: true, supportedActions: [],
                                          dialogsSupported: true, dialogs: [Self.key], messages: [], provisional: [], clipped: true)
        #expect(throws: Refusal.unanswerable) { try NotificationAnswer.checkConsent(dialog: "h", in: thread) }
        try NotificationAnswer.checkConsent(dialog: Self.key.id, in: thread)
    }

    @Test func optionsThatReadTheSameAreToldApartByNumber() throws {
        let deploy = NativeThreadDialog(id: "d", kind: .select, title: "Deploy?", options: ["Deploy\nto staging", "Deploy\nto production"])
        #expect(try answer(.option(2), to: .dialog("d"), among: [deploy]).answer == .select(value: "Deploy\nto production"))
        #expect(throws: Refusal.unanswerable) { try answer(.words("Deploy"), to: .dialog("d"), among: [deploy]) }
    }

    @Test func withoutAnIDTheAlertsWordsMustNameOneQuestion() throws {
        let long = NativeThreadDialog(id: "long", kind: .input, title: String(repeating: "word ", count: 60) + "?")
        let cut = String(long.title.prefix(NotificationAnswer.wordsLimit)).trimmingCharacters(in: .whitespaces)
        #expect(try answer(.words("order_id"), to: .words("Which key?"), among: [long, Self.key]).dialog == "d1")
        #expect(try answer(.words("yes"), to: .words(cut), among: [long]).dialog == "long", "the host cuts a long question")
        #expect(throws: Refusal.answered) { try answer(.words("order_id"), to: .words("Which key?"), among: []) }
        #expect(throws: Refusal.unsure, "another question waits now") { try answer(.words("order_id"), to: .words("Which branch?"), among: [Self.key]) }
        #expect(throws: Refusal.unsure, "two read the same") { try answer(.words("order_id"), to: .words("Which key?"), among: [Self.key, Self.name]) }
        #expect(throws: Refusal.unsure, "other options") {
            try answer(.words("order_id"), to: .words("Which key?", options: ["order_id", "customer_id"]), among: [Self.key])
        }
        let confirm = NativeThreadDialog(id: "c", kind: .confirm, title: "Run this command?", message: "git push --force")
        #expect(throws: Refusal.unsure, "the alert never showed the command") {
            try answer(.words("Yes"), to: .words("Run this command?"), among: [confirm])
        }
    }
}
