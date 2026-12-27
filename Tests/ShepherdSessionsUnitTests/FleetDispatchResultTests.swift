import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdSessions

@Suite("Fleet dispatch result")
struct FleetDispatchResultTests {
    @Test func theTaskBranchTakesPriorityOverTheStartingBranch() {
        let task = "Push to the existing branch fix/payment."
        let record = FleetDispatchRecord(parentHostID: UUID(), parentHostName: "Studio Mac", parentTitle: "Payment review",
                                         title: "Check payments", task: task, repoKey: "github.com/acme/web", createdAt: 1)
        let footer = "Payment review on Studio Mac to do the task above. You start on fleet/check-payments; commit and push (git push -u origin fleet/check-payments) unless the task names another branch. Your last message goes back to whoever sent you."
        #expect(FleetDispatch.prompt(for: record, branch: "fleet/check-payments") == task + FleetDispatchProtocol.promptSeparator + footer)
    }

    @Test func theCheckoutNoticeIsSeparateFromCommittedWork() {
        let branch = "fleet/checkout-notes"
        let committed = "Branch fleet/checkout-notes: 1 commit ahead of the start, pushed to origin, 1 file changed (+2 -1)."
        let prefix = "[from: Checkout notes on Build Mac, an agent, not the user. Reply with agent_send only if this asks for a reply.] Result from Checkout notes on Build Mac:\nUpdated the notes.\n\n"
        var record = FleetDispatchRecord(parentHostID: UUID(), parentHostName: "Studio Mac", targetHostName: "Build Mac", title: "Checkout notes",
                                         task: "Update the notes.", repoKey: "github.com/acme/web", branch: branch, resultText: "Updated the notes.", createdAt: 1)
        let cases: [(Int?, Int?, Bool?, String)] = [
            (nil, nil, nil, ""), // Older receiver.
            (0, 0, nil, ""),
            (1, 0, nil, " Uncommitted in the checkout on Build Mac: 1 file (1 modified). Counts include any edits sent with the dispatch."),
            (0, 1, nil, " Uncommitted in the checkout on Build Mac: 1 file (1 untracked). Counts include any edits sent with the dispatch."),
            (2, 1, nil, " Uncommitted in the checkout on Build Mac: 3 files (2 modified, 1 untracked). Counts include any edits sent with the dispatch."),
            (nil, nil, true, " Could not check the checkout for uncommitted work."),
            (-1, 2, nil, ""),
            (Int.max, 1, nil, ""),
        ]
        for (modified, untracked, failed, notice) in cases {
            record.resultBranchFacts = FleetBranchFacts(branch: branch, head: "abc", ahead: 1, pushed: true, filesChanged: 1, insertions: 2, deletions: 1,
                                                       uncommittedModified: modified, uncommittedUntracked: untracked, uncommittedCheckFailed: failed)
            #expect(FleetDispatch.resultMessage(record) == prefix + committed + notice)
        }
        record.resultBranchFacts = FleetBranchFacts(branch: branch, uncommittedModified: 1, uncommittedUntracked: 0)
        #expect(FleetDispatch.resultMessage(record) == prefix + "Branch fleet/checkout-notes: branch work unavailable." + cases[2].3)
        record.resultBranchFacts = nil
        #expect(FleetDispatch.resultMessage(record) == prefix + "Branch fleet/checkout-notes: branch work unavailable.")
        record.branch = nil
        record.resultBranchFacts = FleetBranchFacts(branch: branch, uncommittedCheckFailed: true)
        #expect(FleetDispatch.resultMessage(record) == prefix + "Branch fleet/checkout-notes: branch work unavailable. Could not check the checkout for uncommitted work.")
    }

    @Test func closeDistinguishesACleanCheckoutFromAFailedCheck() {
        #expect(FleetDispatch.closeCheckoutReport(0) == "Kept the checkout, branches, and saved conversation; unverified output was left alone.")
        #expect(FleetDispatch.closeCheckoutReport(1).contains("including 1 uncommitted file in the checkout;"))
        #expect(FleetDispatch.closeCheckoutReport(nil).hasSuffix("Could not check the checkout for uncommitted work."))
    }

    /// The Mac that was to run a thread refused its model: the sender hears a code it already draws and a few words of its own,
    /// never a probe's text, and never the code of a worktree that failed.
    @Test func aModelTheReceivingMacCannotStartIsSaidAsThatAndNothingElse() {
        typealias Problem = LaunchInventory.Problem
        for problem in [Problem.unavailable, .noModels] {
            let refusal = FleetDispatch.launchRefusal(problem, model: "codex:openai/gpt-y")
            #expect(refusal.code == FleetDispatchCode.modelMissing && refusal.detail == "codex:openai/gpt-y")
        }
        let notReady: [(Problem, String)] = [
            (.disabled, "codex is switched off there"), (.notInstalled, "codex isn't installed there"), (.unknownHarness, "codex isn't installed there"),
            (.incompatible, "codex can't run this kind of thread"), (.checking, "its sign-in couldn't be verified"),
            (.ambiguous, "several harnesses offer the model"), (.unsupportedThinking, "the model's reasoning level"),
            (.unknownThinking, "the model's reasoning level"), (.invalidModel, "the model needs provider/model"),
            (.conflictingHarness, "the model needs provider/model"),
        ]
        for (problem, detail) in notReady {
            let refusal = FleetDispatch.launchRefusal(problem, model: "codex:openai/gpt-y")
            #expect(refusal.code == FleetDispatchCode.hostNotReady && refusal.detail == detail)
            #expect(refusal.detail.count <= 40, "short enough for the sent row's few words")
        }
        #expect(FleetDispatch.launchRefusal(.disabled, model: "openai/gpt-y").detail == "its harness is switched off there")
        #expect(FleetDispatch.launchRefusal(.unavailable, model: nil).detail == "for it")
    }

    /// What a Mac tells the fleet it can start is its launch inventory and nothing else: pi's models bare and another harness's led by
    /// its id, a harness that couldn't be read named as unverified, and one that is off, missing or signed out not there at all.
    @Test func aMacOffersOnlyWhatItsHarnessesConfirmedAndNamesTheOnesItCouldNotRead() {
        let inventory = LaunchInventory(
            choices: [.init(engine: .pi, model: "anthropic/claude-x", levels: nil), .init(engine: .kestrel, model: "openai/gpt-y", levels: [.off]),
                      .init(engine: .codex, model: "openai/gpt-z", levels: nil), .init(engine: .pi, model: "anthropic/claude-x", levels: nil)],
            problems: [.codex: .checking, .claude: .disabled, .antigravity: .noModels, .muse: .notInstalled])
        let offer = FleetReadiness.Offer(inventory)
        #expect(offer.models == ["anthropic/claude-x", "kestrel:openai/gpt-y"], "a harness with a problem offers nothing, and a row is said once")
        #expect(offer.unverified == ["codex"], "only a check that couldn't be made is unknown: off, missing and signed out are known")
        #expect(FleetReadiness.Offer(LaunchInventory(choices: [], problems: [.pi: .noModels])) == FleetReadiness.Offer(models: []))
    }

    @Test func aMovedThreadIsStartedOnTheHarnessItRanOn() {
        func handoff(_ model: String?, _ engine: AgentEngine?) -> FleetMoveHandoff {
            FleetMoveHandoff(agentID: AgentID(rawValue: "a"), sessionID: "s", name: "n", nameIsFinal: true, model: model, movedAt: 1, engine: engine)
        }
        #expect(FleetDispatch.movedModel(handoff("anthropic/claude-x", nil)) == "pi:anthropic/claude-x", "never left bare for another harness to take")
        #expect(FleetDispatch.movedModel(handoff("anthropic/claude-x", .kestrel)) == "kestrel:anthropic/claude-x")
        #expect(FleetDispatch.movedModel(handoff(nil, nil)) == nil && FleetDispatch.movedModel(handoff("", .kestrel)) == "kestrel:")
    }
}
