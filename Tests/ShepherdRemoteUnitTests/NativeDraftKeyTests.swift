import Foundation
import Testing
import ShepherdCore
import ShepherdRemote
import ShepherdTestKit

@Suite("Device draft keys")
struct NativeDraftKeyTests {
    @Test func draftsAndImageNoticesStayWithTheirHostAndAgent() {
        let first = UUID(), second = UUID()
        let a = AgentID(rawValue: "a"), b = AgentID(rawValue: "b")
        let key = NativeDraftKey.text(host: first, agent: a)
        #expect(key == NativeDraftKey.text(host: first, agent: a))
        #expect(key != NativeDraftKey.text(host: second, agent: a))
        #expect(key != NativeDraftKey.text(host: first, agent: b))
        #expect(key != NativeDraftKey.images(host: first, agent: a))
        #expect(key.hasPrefix(NativeDraftKey.prefix(host: first)))
        #expect(!key.hasPrefix(NativeDraftKey.prefix(host: second)))
    }

    @Test @MainActor func aSentPromptIsNotSavedAgainByTheFormThatSentIt() {
        let defaults = ScratchDefaults()
        var form = NewThreadPromptDraft(defaults: defaults)
        form.save("Fix the flaky test", replacing: "")
        form.send("Fix the flaky test")
        form.opened()
        // Dictation's last words, written as the form goes.
        form.save("Fix the flaky test.", replacing: "")
        #expect(NewThreadPromptDraft(defaults: defaults).restored.isEmpty)

        // The thread failed to start: the form is back, and saves again.
        form.failed("Fix the flaky test.")
        #expect(NewThreadPromptDraft(defaults: defaults).restored == "Fix the flaky test.")
        form.save("Fix the flaky test today", replacing: "")
        #expect(NewThreadPromptDraft(defaults: defaults).restored == "Fix the flaky test today")
    }

    @Test @MainActor func aFormOpenedWhileAnotherSendsKeepsItsOwnPrompt() {
        let defaults = ScratchDefaults()
        var first = NewThreadPromptDraft(defaults: defaults)
        first.save("Rename the module", replacing: "")
        first.send("Rename the module")
        var second = NewThreadPromptDraft(defaults: defaults)
        #expect(second.restored.isEmpty, "the prompt being sent is not offered again")
        second.save("", replacing: "")
        #expect(NativeDraftKey.newThreadPrompt(in: defaults) == "Rename the module", "an empty field leaves the copy in flight")
        second.save("Write the changelog", replacing: "")
        first.opened()
        #expect(second.restored == "Write the changelog")

        // A failed send doesn't replace what was typed since.
        second.send("Write the changelog")
        let third = NewThreadPromptDraft(defaults: defaults)
        third.save("Bump the version", replacing: "")
        second.failed("Write the changelog")
        #expect(third.restored == "Bump the version")
    }

    @Test @MainActor func aSendThatFailsKeepsItsPromptForTheNextForm() {
        let defaults = ScratchDefaults()
        var form = NewThreadPromptDraft(defaults: defaults)
        form.save("Profile the launch", replacing: "")
        form.send("Profile the launch")
        form.failed("Profile the launch")
        #expect(NewThreadPromptDraft(defaults: defaults).restored == "Profile the launch")
    }
}
