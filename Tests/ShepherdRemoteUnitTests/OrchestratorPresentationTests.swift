import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// The Orchestrators' lead rows, Work groups and work events, as the Mac, iPhone and iPad all say them.
@Suite("Orchestrator presentation")
struct OrchestratorPresentationTests {
    private let rowan = OrchestratorEngineer(name: "Rowan", expertise: "notification replay")
    private let mira = OrchestratorEngineer(name: "Mira", expertise: "verification")
    private let space = SpaceID()
    private let start = Date(timeIntervalSince1970: 1_000)

    private func assignment(_ engineer: OrchestratorEngineer, _ title: String, _ phase: OrchestratorAssignment.Phase,
                            initiative: InitiativeID? = nil, age: TimeInterval = 0, detail: String = "") -> OrchestratorAssignment {
        OrchestratorAssignment(engineerID: engineer.id, initiativeID: initiative, spaceID: space, title: title, phase: phase,
                               detail: detail, updatedAt: start.addingTimeInterval(age))
    }

    // MARK: Rows

    @Test func newestLeadFirstAndStoppedOrWorkingSummarized() {
        let old = OrchestratorSummary(name: "Billing", working: 0, updatedAt: start)
        let busy = OrchestratorSummary(name: "Search", working: 3, updatedAt: start.addingTimeInterval(10))
        let stopped = OrchestratorSummary(name: "Docs", stopped: true, updatedAt: start.addingTimeInterval(5))
        let rows = OrchestratorLeadRow.rows(leads: [old, busy, stopped], selected: stopped.id, showing: true)
        #expect(rows.map(\.name) == ["Search", "Docs", "Billing"])
        #expect(rows.map(\.summary) == ["3 working", "stopped", nil])
        #expect(rows.map(\.selected) == [false, true, false])
    }

    @Test func blankConversationLeadsTheListUntilTheHostKnowsIt() {
        let known = OrchestratorSummary(name: "Billing")
        let blank = OrchestratorID()
        let rows = OrchestratorLeadRow.rows(leads: [known], selected: blank, showing: true)
        #expect(rows.first?.id == blank)
        #expect(rows.first?.isNew == true)
        #expect(rows.first?.name == OrchestratorLeadRow.blankName)
        #expect(rows.first?.selected == true)
        // Once the first message lands, the host lists it and no placeholder remains.
        let listed = OrchestratorLeadRow.rows(leads: [known, OrchestratorSummary(id: blank, name: "Replay")], selected: blank, showing: true)
        #expect(listed.filter(\.isNew).isEmpty)
    }

    @Test func nothingIsSelectedWhileAnotherPageShows() {
        let lead = OrchestratorSummary(name: "Billing")
        #expect(OrchestratorLeadRow.rows(leads: [lead], selected: lead.id, showing: false).allSatisfy { !$0.selected })
    }

    // MARK: Work

    @Test func groupsByInitiativeWithUnassignedLastAndLiveWorkFirst() {
        let release = OrchestratorInitiative(title: "Release", stopped: true)
        let result = OrchestratorResult(
            engineers: [rowan, mira], initiatives: [release],
            assignments: [
                assignment(rowan, "Replay test", .verified, initiative: release.id, age: 30),
                assignment(mira, "Verify fix", .running, initiative: release.id, age: 10),
                assignment(rowan, "Scout", .reported, age: 5),
            ])
        let work = OrchestratorWork(result)
        #expect(work.groups.map(\.title) == ["Release", OrchestratorWork.unassignedTitle])
        #expect(work.groups[0].stopped)
        #expect(work.groups[0].rows.map(\.title) == ["Verify fix", "Replay test"])
        #expect(work.total == 3)
        #expect(work.working == 1)
    }

    @Test func inspectorGroupsByStatusEvenForAnEngineerOnTwoInitiatives() {
        let first = OrchestratorInitiative(title: "Notifications")
        let second = OrchestratorInitiative(title: "Release")
        let snapshot = OrchestratorResult(engineers: [rowan, mira], initiatives: [first, second], assignments: [
            assignment(rowan, "Replay", .reported, initiative: first.id),
            assignment(rowan, "Archive", .waiting, initiative: second.id),
            assignment(mira, "Build", .failed),
            assignment(mira, "Confirm stop", .unknown),
            assignment(mira, "Test", .verified),
        ])
        let work = OrchestratorWork(snapshot)
        #expect(work.statusGroups.map(\.title) == ["In progress", "Needs attention", "Waiting", "Completed"])
        #expect(work.statusGroups.first { $0.title == "Needs attention" }?.rows.map(\.phase) == [.unknown, .failed])
        #expect(work.statusGroups.first { $0.title == "Waiting" }?.rows.map(\.phase) == [.waiting])
        #expect(OrchestratorWork(snapshot, query: "Rowan").statusGroups.flatMap(\.rows).map(\.title) == ["Replay", "Archive"])
    }

    @Test func stoppingAndUnconfirmedWorkNeedsAttention() {
        let result = OrchestratorResult(engineers: [rowan], assignments: [
            assignment(rowan, "A", .stopping), assignment(rowan, "B", .unknown), assignment(rowan, "C", .stopped), assignment(rowan, "D", .running),
        ])
        let work = OrchestratorWork(result)
        #expect(work.needsAttention == 2)
        #expect(work.groups[0].rows.first { $0.title == "B" }?.phaseWord == "unconfirmed")
        #expect(work.groups[0].rows.last?.title == "C")
    }

    @Test func searchMatchesEngineerExpertiseDetailInitiativeAndPhase() {
        let release = OrchestratorInitiative(title: "Release")
        let result = OrchestratorResult(engineers: [rowan, mira], initiatives: [release], assignments: [
            assignment(rowan, "Replay test", .running, initiative: release.id, detail: "eleven-second replay"),
            assignment(mira, "Verify fix", .waiting),
        ])
        #expect(OrchestratorWork(result, query: "ROWAN").groups.flatMap(\.rows).map(\.title) == ["Replay test"])
        #expect(OrchestratorWork(result, query: "verification").groups.flatMap(\.rows).map(\.title) == ["Verify fix"])
        #expect(OrchestratorWork(result, query: "eleven").groups.flatMap(\.rows).map(\.title) == ["Replay test"])
        #expect(OrchestratorWork(result, query: "release").groups.flatMap(\.rows).count == 1)
        #expect(OrchestratorWork(result, query: "waiting").groups.flatMap(\.rows).map(\.title) == ["Verify fix"])
        let none = OrchestratorWork(result, query: "zzz")
        #expect(none.isEmpty)
        #expect(none.total == 2)
    }

    @Test func emptyInitiativeShowsUntilASearchNarrows() {
        let idle = OrchestratorInitiative(title: "Later", stopped: true)
        let result = OrchestratorResult(engineers: [rowan], initiatives: [idle], assignments: [assignment(rowan, "A", .running)])
        #expect(OrchestratorWork(result).groups.map(\.title) == ["Later", OrchestratorWork.unassignedTitle])
        #expect(OrchestratorWork(result, query: "A").groups.map(\.title) == [OrchestratorWork.unassignedTitle])
    }

    @Test func aModelReadsByItsNameAndIsFoundByItsNameOrID() throws {
        let work = OrchestratorAssignment(engineerID: rowan.id, spaceID: space, title: "Replay test", phase: .running, model: "anthropic/claude-opus-4-6")
        let result = OrchestratorResult(engineers: [rowan], assignments: [work])
        let names = ModelNameLookup([ModelListing(models: ["anthropic/claude-opus-4-6"], defaultModel: nil, names: ["anthropic/claude-opus-4-6": "Claude Opus 4.6"])])
        let row = try #require(OrchestratorWork.row(work.id, in: result))
        #expect(row.heading(names: names) == "Rowan · working · Claude Opus 4.6")
        #expect(row.heading(names: .none) == "Rowan · working · anthropic/claude-opus-4-6")
        for query in ["opus 4.6", "claude-opus-4-6"] {
            #expect(OrchestratorWork(result, query: query, names: names).groups.flatMap(\.rows).count == 1)
        }
    }

    @Test func workNamingAnUnlistedInitiativeIsNotLost() {
        let result = OrchestratorResult(engineers: [rowan], assignments: [assignment(rowan, "A", .queued, initiative: InitiativeID())])
        #expect(OrchestratorWork(result).groups.map(\.title) == [OrchestratorWork.unassignedTitle])
        #expect(OrchestratorWork(nil).groups.isEmpty)
    }

    /// Work nobody has started, that failed, or that nobody can vouch for is amber, as the Mac draws it.
    @Test(arguments: [(OrchestratorAssignment.Phase.queued, OrchestratorTone.attention), (.waiting, .attention), (.running, .working),
                      (.reported, .working), (.verified, .done), (.failed, .attention), (.stopping, .attention), (.stopped, .stopped),
                      (.unknown, .attention)])
    func eachPhaseHasOneTone(phase: OrchestratorAssignment.Phase, tone: OrchestratorTone) {
        #expect(OrchestratorTone(phase) == tone)
    }

    @Test func aRowSaysWhatTheEngineerSaidElseWhereItStands() {
        let quiet = assignment(mira, "Verify fix", .unknown)
        let told = assignment(rowan, "Replay test", .running, detail: "Checking delayed deliveries")
        let result = OrchestratorResult(engineers: [rowan, mira], assignments: [quiet, told])
        #expect(OrchestratorWork.row(quiet.id, in: result)?.line == "Unconfirmed · Mira")
        #expect(OrchestratorWork.row(told.id, in: result)?.line == "Checking delayed deliveries · Rowan")
        #expect(OrchestratorWork.row(told.id, in: result)?.heading(names: .none) == "Rowan · working")
        #expect(OrchestratorWork.row(told.id, in: result)?.spoken == "Replay test, Rowan, working")
        // A record read alone takes its engineer from the conversation.
        #expect(OrchestratorWork.row(told.id, in: OrchestratorResult(assignments: [told]), result)?.engineer == "Rowan")
        #expect(OrchestratorWork.row(nil, in: result) == nil)
    }

    // MARK: Work events

    @Test func anEventNamesItsEngineer() {
        let work = assignment(rowan, "Replay test", .running)
        let result = OrchestratorResult(engineers: [rowan], assignments: [work])
        func label(_ kind: OrchestratorEntry.Kind, known: Bool = true) -> String? {
            OrchestratorEvent.label(OrchestratorEntry(kind: kind, text: "t", assignmentID: known ? work.id : nil), in: result)
        }
        #expect(label(.evidence) == "Evidence from Rowan" && label(.file) == "Evidence from Rowan")
        #expect(label(.failure) == "Rowan failed" && label(.progress) == "Rowan" && label(.usage) == "Rowan")
        #expect(label(.evidence, known: false) == "Evidence" && label(.failure, known: false) == "Failed" && label(.progress, known: false) == nil)
    }

    @Test func onlyTeamEntriesNamingAnAssignmentOpenWork() {
        let id = AssignmentID()
        #expect(OrchestratorEvent.opensWork(OrchestratorEntry(kind: .evidence, text: "t", assignmentID: id)))
        #expect(!OrchestratorEvent.opensWork(OrchestratorEntry(kind: .evidence, text: "t")))
        #expect(!OrchestratorEvent.opensWork(OrchestratorEntry(kind: .person, text: "t", assignmentID: id)))
        #expect(!OrchestratorEvent.opensWork(OrchestratorEntry(kind: .lead, text: "t", assignmentID: id)))
    }
}
