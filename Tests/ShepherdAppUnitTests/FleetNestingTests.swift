import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

/// A thread another thread started on another Mac, in the sidebar (FleetSubthreads): it nests under the thread that sent it with its Mac and stage on a second line,
/// work with no thread yet has a row of its own, a sender says what it sent and folds more than two, a thread that is back stays under it, one
/// that asks you stays in Needs you too, and one whose sender isn't here is a flat "sent by" row. Threads `agent_spawn` started here nest the same way.
/// The sender and what it sent are one unit, placed by the sender's own state: a sent thread starting or finishing never moves the sender.
/// The Spaces tree nests nothing.
@Suite("Fleet sidebar sent threads")
@MainActor
struct FleetNestingTests {
    static let thisMac = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let miniFleet = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    static let miniLink = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    static let studioFleet = UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!

    let space = Fixture.space("acme-web")
    let remoteSpace = Fixture.space("acme-web", path: "/srv/acme-web")

    func agent(_ name: String, _ status: AgentStatus, in space: Space, at: Double = 10, from: (host: UUID, name: String, agent: AgentID?)? = nil,
               title: String = "Speed up checkout CI", dispatch: UUID = UUID()) -> Agent {
        var agent = Fixture.agent(name, in: space).agent
        agent.status = status
        agent.lastActiveAt = at
        agent.dispatchedFrom = from.map {
            DispatchedFrom(hostID: $0.host, hostName: $0.name, agentID: $0.agent, agentTitle: title, dispatchID: dispatch, at: at)
        }
        return agent
    }

    func record(_ state: FleetDispatchState, id: UUID = UUID(), parent: AgentID?, title: String = "Fix flaky payment test", target: UUID? = FleetNestingTests.miniFleet,
                host: String? = "Mac mini", kind: FleetDispatchRecord.Kind = .agentDispatch, at: Double = 10, clone: String? = nil,
                parentTitle: String = "Speed up checkout CI") -> FleetDispatchRecord {
        var record = FleetDispatchRecord(id: id, kind: kind, parentAgentID: parent, parentHostID: Self.thisMac, parentHostName: "MacBook Pro", parentTitle: parentTitle,
                                         targetHostID: target, targetHostName: host, state: state, title: title, task: "", repoKey: "github.com/acme/web",
                                         clone: clone.map { FleetCloneProgress(name: $0, source: "github.com/acme/web") }, createdAt: at)
        record.updatedAt = at
        return record
    }

    func host(_ agents: [Agent], fleetID: UUID? = FleetNestingTests.miniFleet, offline: Bool = false) -> SidebarSource.Host {
        SidebarSource.Host(id: Self.miniLink, name: "Mac mini", state: ShepherdState(spaces: [remoteSpace], agents: agents), offline: offline, fleetID: fleetID)
    }

    func source(local: [Agent], hosts: [SidebarSource.Host] = [], records: [FleetDispatchRecord] = [], macs: [UUID: String] = [:],
                dismissed: Set<UUID> = []) -> SidebarSource {
        SidebarSource(local: ShepherdState(spaces: [space], agents: local), localFleetID: Self.thisMac, hosts: hosts,
                      fleet: SidebarFleet(records: records, macs: macs, dismissed: dismissed))
    }

    func lists(_ source: SidebarSource, open: Set<String> = []) -> SidebarLists {
        SidebarDerivation.lists(source).presented(selected: nil, shortcuts: false, openFolds: open)
    }

    func line(_ row: SidebarListRow?) -> String? { row?.subtitle?.text }

    /// A sender on This Mac, and the threads it sent to the mini, each with the record its dispatch has.
    func sender(sending states: [FleetDispatchState], status: AgentStatus = .working) -> (sender: Agent, children: [Agent], records: [FleetDispatchRecord]) {
        let sender = agent("Speed up checkout CI", status, in: space)
        var children: [Agent] = [], records: [FleetDispatchRecord] = []
        for (index, state) in states.enumerated() {
            let dispatch = UUID()
            let title = "Task \(index + 1)"
            children.append(agent(title, state == .done ? .done : .working, in: remoteSpace, at: 20 + Double(index),
                                  from: (Self.thisMac, "MacBook Pro", sender.id), dispatch: dispatch))
            records.append(record(state, id: dispatch, parent: sender.id, title: title, at: 20 + Double(index)))
        }
        return (sender, children, records)
    }

    // MARK: Nesting

    @Test func aThreadAThreadStartedSitsUnderItAsAnyThreadWithItsMacTag() {
        let (sender, children, records) = self.sender(sending: [.running])
        let other = agent("Migrate orders", .working, in: space, at: 30)
        let built = lists(source(local: [sender, other], hosts: [host(children)], records: records))
        #expect(built.working.map(\.title) == ["Migrate orders", "Speed up checkout CI", "Task 1"])
        let nested = built.working[2]
        #expect(nested.fleetNested && nested.leading == .dot(.running), "the dot a running thread has")
        #expect(!nested.continuesBranch, "the only child ends the branch")
        #expect(nested.childHost == "Mac mini")
        #expect(nested.contextDescription.hasPrefix("Mac mini, "))
        #expect(nested.displayedSubtitle?.text == "running")
        #expect(nested.accessory == SHSidebarRow.Accessory.none, "the Mac is in its second line, not a tag")
        #expect(line(nested) == "mini, working", "the Mac, then where the thread is")
        #expect(line(built.working[1]) == "1 sent", "its starter says how many it sent")
        #expect(built.working[1].fold == nil, "one or two don't fold")
    }

    @Test func anIdleSendersGroupStaysInPlaceWhileWhatItSentWorksAndFinishes() {
        // The sender is idle, so it sits in Recents between two others; the thread it sent is working, then done, then read.
        let (sender, children, records) = self.sender(sending: [.running], status: .idle)
        let newer = agent("Migrate orders", .idle, in: space, at: 30), older = agent("Bump Swift tools", .idle, in: space, at: 5)
        let expected = ["Migrate orders", "Speed up checkout CI", "Task 1", "Bump Swift tools"]
        let built = lists(source(local: [newer, sender, older], hosts: [host(children)], records: records))
        #expect(built.recents.map(\.title) == expected, "the sender stays where its own state puts it, its thread under it")
        #expect(built.recents.map(\.fleetNested) == [false, false, true, false])
        #expect(built.working.isEmpty && built.done.isEmpty, "the group is shown once, in one place")
        var finished = children
        finished[0].status = .done
        var back = records
        back[0].state = .done
        let source = source(local: [newer, sender, older], hosts: [host(finished)], records: back)
        let after = lists(source)
        #expect(after.recents.map(\.title) == expected, "neither moves when the sent thread finishes")
        #expect(after.recents[2].fleetNested && after.recents[2].completion != nil && after.done.isEmpty)
        #expect(line(after.recents[2]) == "mini, done", "under its sender it needn't say who sent it")
        let read = SidebarDerivation.lists(source, seen: [after.recents[2].id: after.recents[2].completion!]).presented(selected: nil, shortcuts: false)
        #expect(read.recents.map(\.title) == expected, "nor once it is read")
    }

    @Test func aWorkingSendersGroupKeepsItsPlaceAndOrderWhileItsThreadsFinish() {
        let sender = agent("Speed up checkout CI", .working, in: space, at: 20)
        let newer = agent("Migrate orders", .working, in: space, at: 30), older = agent("Bump Swift tools", .working, in: space, at: 5)
        let first = started("Split slow UI tests", by: sender, at: 40), second = started("Shard UI tests", by: sender, at: 41)
        let expected = ["Migrate orders", "Speed up checkout CI", "Split slow UI tests", "Shard UI tests", "Bump Swift tools"]
        #expect(lists(source(local: [newer, sender, older, first, second])).working.map(\.title) == expected)
        // The first one finishes (and was active last); then both have.
        var done = first
        done.status = .done
        done.lastActiveAt = 50
        let one = lists(source(local: [newer, sender, older, done, second]))
        #expect(one.working.map(\.title) == expected && one.done.isEmpty, "a finished one keeps its place under its sender")
        var other = second
        other.status = .idle
        let both = lists(source(local: [newer, sender, older, done, other]))
        #expect(both.working.map(\.title) == expected && both.working.map(\.fleetNested) == [false, false, true, true, false])
        #expect(both.recents.isEmpty && both.done.isEmpty)
    }

    @Test func aFinishedSentThreadIsStillNextForYou() {
        let sender = agent("Speed up checkout CI", .idle, in: space)
        var child = started("Split slow UI tests", by: sender)
        child.status = .done
        child.completedAt = 30
        let built = SidebarDerivation.lists(source(local: [sender, child]))
        #expect(built.recents.map(\.title) == ["Speed up checkout CI", "Split slow UI tests"] && built.done.isEmpty)
        #expect(built.supervisionQueues.needingYou == [.local(child.id)], "Next reads its own state, not where it is drawn")
    }

    @Test func aPinnedSenderKeepsItsPlaceWithItsWorkingThread() {
        let (sender, children, records) = self.sender(sending: [.running], status: .idle)
        var pins = SidebarPins()
        pins.pin(.local(sender.id))
        let built = SidebarDerivation.lists(source(local: [sender], hosts: [host(children)], records: records), pins: pins)
        #expect(built.pinned.first?.id == .local(sender.id), "a pinned sender stays pinned")
        #expect(!built.working.contains { $0.id == .local(sender.id) })
    }

    @Test func noRowSpeaksOfSendingOrDispatching() {
        let (sender, children, records) = self.sender(sending: [.running, .running, .delivering, .done])
        let waiting = [record(.placing, parent: sender.id, title: "Rebuild search index", target: nil, host: nil, at: 11),
                       record(.heldLimit, parent: sender.id, title: "Audit feature flags", target: nil, host: nil, at: 14),
                       record(.preparing, parent: nil, title: "Backfill totals", kind: .userThread, at: 15)]
        let built = lists(source(local: [sender], hosts: [host(children)], records: records + waiting), open: [SidebarSent.foldKey(.local(sender.id))])
        let words = built.all.flatMap { [$0.subtitle?.text, $0.accessibilityLabel, $0.help] }.compactMap { $0?.lowercased() }
        #expect(!words.contains { text in ["dispatch", "placing", "held ·", "sends live"].contains { text.contains($0) } })
    }

    @Test func aThreadThatCameFromAnotherMacIsAsAnyThreadHere() {
        // The sender is the mini's: this Mac has no record, and the thread is as any thread here: no tag.
        let sender = agent("Speed up checkout CI", .working, in: remoteSpace)
        let child = agent("Fix flaky payment test", .working, in: space, at: 50, from: (Self.miniFleet, "Mac mini", sender.id))
        let built = lists(source(local: [child], hosts: [host([sender])]))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Fix flaky payment test"])
        let alone = lists(source(local: [child])).working.first
        #expect(built.working[1].fleetNested && built.working[1].subtitle == alone?.subtitle && built.working[1].accessory == alone?.accessory)
    }

    // MARK: Starting

    @Test func workThatHasNoThreadYetIsANormalRowInAStartingState() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        let records = [
            record(.placing, parent: sender.id, title: "Rebuild search index", target: nil, host: nil, at: 11),
            record(.waitingRoom, parent: sender.id, title: "Lint the monorepo", target: nil, host: nil, at: 12),
            record(.waitingWake, parent: sender.id, title: "Split slow UI tests", target: Self.studioFleet, host: "Mac Studio", at: 13),
            record(.heldLimit, parent: sender.id, title: "Audit feature flags", target: nil, host: nil, at: 14),
            record(.preparing, parent: sender.id, title: "Port the web client", at: 15, clone: "payments-web"),
            record(.preparing, parent: sender.id, title: "Backfill order totals", target: Self.thisMac, host: "MacBook Pro", at: 16),
        ]
        let built = lists(source(local: [sender], records: records), open: [SidebarSent.foldKey(.local(sender.id))])
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Rebuild search index", "Lint the monorepo", "Split slow UI tests", "Audit feature flags",
                                              "Port the web client", "Backfill order totals"])
        #expect(built.working.dropFirst().map { line($0) } == ["starting", "Auto, no Mac has room", "studio, goes when it wakes",
                                                               "waiting for another thread to finish", "mini, cloning payments-web", "starting"])
        #expect(built.working.dropFirst().allSatisfy { $0.accessory == SHSidebarRow.Accessory.none }, "the Mac is in the words, none for This Mac")
        #expect(built.working.dropFirst().map(\.leading) == [.dot(.idle), .dot(.idle), .dot(.idle), .dot(.idle), .dot(.running), .dot(.running)])
        #expect(built.working.dropFirst().allSatisfy { $0.fleetNested }, "a thread another thread started nests under it")
        #expect(built.working.dropFirst().map(\.id) == records.map { .dispatch($0.id) })
        #expect(line(built.working[0]) == "6 sent", "its starter says how many it sent")
    }

    @Test func aStartingRowBecomesTheRealThreadWhenItStarts() {
        let (sender, children, records) = self.sender(sending: [.preparing])
        // Before: the record only. After: the thread, drawn as itself and never twice.
        let before = lists(source(local: [sender], records: records))
        #expect(before.working.map(\.id) == [.local(sender.id), .dispatch(records[0].id)])
        let after = lists(source(local: [sender], hosts: [host(children)], records: records))
        #expect(after.all.filter { $0.id.dispatchID != nil }.isEmpty)
        #expect(after.working.map(\.title) == ["Speed up checkout CI", "Task 1"] && after.working[1].accessory == SHSidebarRow.Accessory.none && line(after.working[1]) == "mini, starting")
    }

    @Test func aUserThreadWaitingForRoomIsANormalStartingRow() {
        let waiting = record(.waitingRoom, parent: nil, title: "Rebuild search index", target: nil, host: nil, kind: .userThread, at: 12)
        let built = lists(source(local: [], records: [waiting]))
        let row = built.working.first
        #expect(row?.title == "Rebuild search index" && row?.id == .dispatch(waiting.id) && row?.fleetNested == false)
        #expect(row?.subtitle == .init("Auto, no Mac has room") && row?.leading == .dot(.idle))
        #expect(built.activity.isEmpty, "a thread that doesn't exist is no thread to continue")
    }

    // MARK: Failed

    @Test func aFailedThreadIsFinishedWithItsReasonInRedForADay() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        var failed = record(.failed, parent: sender.id, title: "Profile cold launch", target: Self.studioFleet, host: "Mac Studio", at: 15)
        failed.failure = FleetDispatchCode.snapshotFailed
        failed.failureDetail = "xcodebuild exited 65"
        failed.updatedAt = Date().timeIntervalSince1970 * 1000
        var stale = record(.failed, parent: sender.id, title: "Old failure", at: 16)
        stale.updatedAt = 1
        let built = lists(source(local: [sender], records: [failed, stale]))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Profile cold launch"], "under its starter, as any thread it started")
        #expect(built.done.isEmpty && built.working[1].fleetNested)
        #expect(built.working[1].subtitle == .init("studio, xcodebuild exited 65", tone: .failed) && built.working[1].accessory == SHSidebarRow.Accessory.none)
        #expect(built.working[1].leading == .dot(.failed))
    }

    /// What the person saw: a thread started from New thread on a Mac that failed before it had a thread. The Mac is named by id on the record.
    func failedUserThread(asking mac: UUID?, detail: String? = "bearcli") -> FleetDispatchRecord {
        var failed = record(.failed, parent: nil, title: "test", target: nil, host: nil, kind: .userThread, at: 15)
        failed.requestedHost = mac?.uuidString
        failed.failure = FleetDispatchCode.hostNotReady
        failed.failureDetail = detail
        failed.updatedAt = Date().timeIntervalSince1970 * 1000
        return failed
    }

    @Test func aFailedThreadWithNoThreadIsDoneNotWorkingAndNamesItsMac() {
        let failed = failedUserThread(asking: Self.studioFleet)
        let macs = [Self.thisMac: "MacBook Pro", Self.studioFleet: "Mac Studio"]
        let built = lists(source(local: [agent("Other", .working, in: space)], records: [failed], macs: macs))
        #expect(built.working.map(\.title) == ["Other"], "it is not work in progress")
        let row = built.done.first
        #expect(built.done.count == 1 && row?.id == .dispatch(failed.id) && row?.title == "test")
        #expect(row?.leading == .dot(.failed) && row?.accessory == SHSidebarRow.Accessory.none)
        #expect(row?.subtitle == .init("studio, bearcli isn't installed", tone: .failed))
        // The Mac has left the fleet: never its id.
        let gone = lists(source(local: [], records: [failed], macs: [Self.thisMac: "MacBook Pro"])).done.first
        #expect(gone?.subtitle == .init("a Mac that left, bearcli isn't installed", tone: .failed))
        #expect(gone?.accessibilityLabel.contains(Self.studioFleet.uuidString) == false && gone?.help.contains(Self.studioFleet.uuidString) == false)
        // And this one, asked for This Mac: no tag.
        let here = lists(source(local: [], records: [failedUserThread(asking: Self.thisMac)], macs: macs)).done.first
        #expect(here?.subtitle?.text == "bearcli isn't installed" && here?.accessory == SHSidebarRow.Accessory.none)
    }

    @Test func aFailedThreadStaysInDoneUntilItIsDeleted() {
        let failed = failedUserThread(asking: Self.studioFleet)
        let live = record(.preparing, parent: nil, title: "Rebuild search index", kind: .userThread, at: 16)
        let macs = [Self.studioFleet: "Mac Studio"]
        let shown = lists(source(local: [], records: [failed, live], macs: macs))
        #expect(shown.done.map(\.id) == [.dispatch(failed.id)])
        #expect(shown.working.map(\.id) == [.dispatch(live.id)])
        let deleted = lists(source(local: [], records: [failed, live], macs: macs, dismissed: [failed.id]))
        #expect(deleted.done.isEmpty && deleted.all.map(\.id) == [.dispatch(live.id)])
    }

    @Test func aFailedThreadAfterADayStaysGone() {
        var stale = failedUserThread(asking: Self.studioFleet)
        stale.updatedAt = 1
        #expect(lists(source(local: [], records: [stale])).all.isEmpty)
    }

    // MARK: Finished, asking, and a sender that isn't here

    @Test func aFinishedThreadStaysUnderItsSenderAndSaysWhoseItWasAlone() {
        let (sender, children, records) = self.sender(sending: [.running, .done])
        let built = lists(source(local: [sender], hosts: [host(children)], records: records))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Task 1", "Task 2"] && built.done.isEmpty)
        let finished = built.working.last
        #expect(finished?.fleetNested == true && finished?.accessory == SHSidebarRow.Accessory.none && line(finished) == "mini, done")
        // Its sender isn't here (this Mac doesn't see it): a finished thread says whose it was.
        let alone = lists(source(local: [], hosts: [host(children)], records: records)).done.first
        #expect(alone?.title == "Task 2" && alone?.fleetNested == false && line(alone) == "mini, sent by Speed up checkout CI")
    }

    @Test func aThreadThatAsksYouIsInNeedsYouAndUnderItsStarter() {
        let (sender, children, records) = self.sender(sending: [.running])
        var asking = children
        asking[0].status = .blocked
        asking[0].waitingOn = "Which shard count?"
        let built = lists(source(local: [sender], hosts: [host(asking)], records: records))
        let alone = lists(source(local: [], hosts: [host(asking)])).needsYou.first
        let inTree = built.working.last
        #expect(inTree?.title == "Task 1" && inTree?.fleetNested == true && line(inTree)?.hasPrefix("From ") == true && inTree?.leading == alone?.leading)
        let inNeedsYou = built.needsYou.first
        #expect(inNeedsYou?.title == "Task 1" && inNeedsYou?.subtitle == inTree?.subtitle && inNeedsYou?.fleetNested == false)
        #expect(inNeedsYou?.displayedSubtitle == nil)
        #expect(inNeedsYou?.accessibilityLabel.contains("From ") == true)
        // The two rows are one thread, so the list needs a different identity for each.
        let items = built.items(collapsed: [])
        #expect(Set(items.map(\.id)).count == items.count)
    }

    @Test func aWalkVisitsAThreadThatAsksYouOnce() {
        let (sender, children, records) = self.sender(sending: [.running])
        var asking = children
        asking[0].status = .blocked
        let later = agent("Profile cold launch", .working, in: space, at: 1)
        let built = lists(source(local: [sender, later], hosts: [host(asking)], records: records))
        let child = SidebarRowID.remote(RemoteAgentRef(hostID: Self.miniLink, agentID: asking[0].id))
        #expect(built.visibleRows(collapsed: []).map(\.id) == [child, .local(sender.id), .local(later.id)])
        // With Needs you folded it is walked under its starter.
        #expect(built.visibleRows(collapsed: [.needsYou]).map(\.id) == [.local(sender.id), child, .local(later.id)])
    }

    @Test func aNestedThreadIsScrolledToByItsRowsOwnIdentity() throws {
        let (sender, children, records) = self.sender(sending: [.running])
        let items = lists(source(local: [sender], hosts: [host(children)], records: records)).items(collapsed: [])
        let child = SidebarRowID.remote(RemoteAgentRef(hostID: Self.miniLink, agentID: children[0].id))
        let listed = try #require(items.first { if case .row(let row) = $0 { row.id == child } else { false } })
        #expect(items.scrollID(of: child) == listed.id && listed.id != AnyHashable(child))
        #expect(items.scrollID(of: .local(sender.id)) == AnyHashable(SidebarRowID.local(sender.id)))
    }

    @Test func aThreadWhoseStarterIsntHereIsAFlatNormalRow() {
        let gone = agent("Fix flaky payment test", .working, in: remoteSpace, at: 5, from: (Self.thisMac, "MacBook Pro", AgentID()))
        let elsewhere = agent("Profile cold launch", .working, in: remoteSpace, at: 6, from: (Self.studioFleet, "Mac Studio", AgentID()), title: "Release prep")
        let byYou = agent("Regenerate API client", .working, in: remoteSpace, at: 7, from: (Self.thisMac, "MacBook Pro", nil))
        let built = lists(source(local: [agent("Speed up checkout CI", .working, in: space)], hosts: [host([gone, elsewhere, byYou])]))
        let plain = lists(source(local: [], hosts: [host([agent("Fix flaky payment test", .working, in: remoteSpace, at: 5)])])).working.first
        #expect(built.working.count == 4 && built.working.allSatisfy { !$0.fleetNested })
        for title in ["Fix flaky payment test", "Profile cold launch", "Regenerate API client"] {
            let row = built.working.first { $0.title == title }
            #expect(row?.subtitle == plain?.subtitle && row?.accessory == .tag("mini"), "\(title): as any thread on the mini")
        }
    }

    // MARK: A starter's rows

    /// Isolated reproduction for the Mac and the paired Home / iPad listing, with no live hosts.
    @Test(arguments: [false, true])
    func orchestratorDisclosure(paired: Bool) throws {
        var lead = agent("Orchestrator", .working, in: space)
        lead.orchestrator = OrchestratorLead()
        let workers = (1...20).map { started("Worker \($0)", by: lead, at: Double($0)) }
        func id(_ agent: Agent) -> SidebarRowID {
            paired ? .remote(RemoteAgentRef(hostID: Self.miniLink, agentID: agent.id)) : .local(agent.id)
        }
        func listing(_ count: Int) -> SidebarLists {
            let agents = [lead] + Array(workers.prefix(count))
            return SidebarDerivation.lists(paired ? source(local: [], hosts: [host(agents)]) : source(local: agents))
        }

        let root = id(lead)
        let key = SidebarSent.foldKey(root)
        let other = SidebarSent.foldKey(.local(AgentID()))
        var open: Set<String> = [other]
        var selections = 0
        var toggles = 0
        func toggle(_ target: String) {
            toggles += 1
            open.formSymmetricDifference([target])
        }
        let lists = listing(20)
        func click(current: Bool) throws {
            let row = try #require(lists.presented(selected: root, shortcuts: false, openFolds: open).orchestrators.first)
            row.activate(isCurrent: current, select: { selections += 1 }, toggle: toggle)
        }
        try click(current: false) // cursor highlight alone isn't focus
        #expect(selections == 1 && open == [other])
        #expect(lists.sentFoldsToReveal(for: root).isEmpty)
        try click(current: true)
        #expect(open == [other, key] && selections == 1 && toggles == 1)
        try click(current: false)
        #expect(open == [other, key] && selections == 2)
        try click(current: true)
        #expect(open == [other] && selections == 2 && toggles == 2)
        for count in [3, 20] {
            let refreshed = listing(count).presented(selected: root, shortcuts: false, openFolds: open)
            #expect(refreshed.orchestrators.map(\.id) == [root])
        }
        #expect(lists.sentFoldsToReveal(for: id(workers[9])) == [key])
        let small = try #require(listing(2).orchestrators.first)
        small.activate(isCurrent: true, select: { selections += 1 }, toggle: toggle)
        #expect(selections == 3 && toggles == 2)
        for selected in [nil, root] {
            let shown = lists.presented(selected: selected, shortcuts: false, openFolds: open)
            let parent = try #require(shown.orchestrators.first)
            let chevron = try #require(parent.disclosure(toggle: toggle))
            let before = toggles
            chevron.toggle()
            #expect(toggles == before + 1 && selections == 3)
            #expect(open.contains(key) != chevron.open && open.contains(other))
        }
    }

    @Test(arguments: [false, true])
    func padDisclosureRetiresChildCursor(chevron: Bool) throws {
        var lead = agent("Orchestrator", .working, in: space)
        lead.orchestrator = OrchestratorLead()
        let workers = (1...3).map { started("Worker \($0)", by: lead, at: Double($0)) }
        let lists = SidebarDerivation.lists(source(local: [], hosts: [host([lead] + workers)]))
        let root = SidebarRowID.remote(RemoteAgentRef(hostID: Self.miniLink, agentID: lead.id))
        let cursor = PadSidebarCursor()
        var selected: SidebarRowID?
        var open: Set<String> = []
        func rows() -> [SidebarListRow] {
            lists.presented(selected: selected, shortcuts: false, openFolds: open).orchestrators
        }
        func toggle(_ key: String) { open.formSymmetricDifference([key]) }
        var deletes: [SidebarRowID] = []
        func key(_ text: String, _ code: UInt16, visible: [SidebarListRow]? = nil) throws {
            let action = try #require(ListNavigation.action(keyCode: code, characters: text, command: false,
                shift: false, option: false, control: false, focus: .init(listEngaged: cursor.engaged)))
            let handled = cursor.handle(action, rows: visible ?? rows(), reveal: { _ in },
                                        confirmDelete: { deletes.append($0.id) })
            #expect(handled)
        }
        cursor.activate(try #require(rows().first), select: { selected = root }, toggle: toggle)
        try #require(selected == root && open.isEmpty)
        func disclose() throws {
            let parent = try #require(rows().first)
            if chevron {
                let fold = try #require(cursor.disclosure(parent, cursorParent: cursor.target(in: rows())?.sentRoot, toggle: toggle))
                fold.toggle()
            } else {
                cursor.activate(parent, select: { Issue.record("repeat tap navigated") }, toggle: toggle)
            }
        }
        try disclose()
        try #require(rows().count == 4)
        try key("j", 38)
        try #require(cursor.id == rows()[1].id)
        try key("k", 40)
        #expect(cursor.id == root)
        try key("j", 38)
        try key("x", 7, visible: [rows()[0]])
        try key("\u{7f}", 51, visible: [rows()[0]])
        #expect(deletes.isEmpty)
        if chevron { selected = cursor.id }
        let displayed = selected
        try disclose()
        #expect(rows().count == 1 && cursor.id == root)
        try disclose()
        #expect(rows().count == 4 && selected == displayed)
        try key("x", 7)
        try key("\u{7f}", 51)
        #expect(deletes == [root, root])
    }

    @Test func moreThanTwoFoldUnderTheirStarter() {
        let (sender, children, records) = self.sender(sending: [.running, .running, .delivering, .done])
        let source = source(local: [sender], hosts: [host(children)], records: records)
        let closed = lists(source)
        #expect(closed.working.map(\.title) == ["Speed up checkout CI"], "folded: only the starter, with its chevron")
        #expect(closed.working[0].fold == SidebarFold(key: SidebarSent.foldKey(.local(sender.id)), open: false))
        let open = lists(source, open: [SidebarSent.foldKey(.local(sender.id))])
        #expect(open.working.map(\.title) == ["Speed up checkout CI", "Task 1", "Task 2", "Task 3", "Task 4"])
        #expect(open.working[0].fold?.open == true)
        #expect(open.working[0].showsBranch && open.working[0].displayedSubtitle == nil)
        #expect(!closed.working[0].showsBranch)
        #expect(closed.working[0].displayedSubtitle?.text == "4 sent · 1 back")
        #expect(open.working.dropFirst().allSatisfy { $0.fleetNested })
        #expect(open.working.map(\.continuesBranch) == [false, true, true, true, false])
        #expect(closed.working.allSatisfy { !$0.continuesBranch })
        #expect(open.done.isEmpty && closed.done.isEmpty, "the one that is finished folds with the rest")
    }

    @Test func shortcutTargetsSkipThreadsUnderAClosedSender() {
        let (sender, children, records) = self.sender(sending: [.running, .running, .delivering, .done])
        let source = source(local: [sender], hosts: [host(children)], records: records)
        let key = SidebarSent.foldKey(.local(sender.id))
        let unfolded = SidebarDerivation.lists(source)
        #expect(unfolded.shortcutRows(collapsed: [], openFolds: []).map(\.title) == ["Speed up checkout CI"], "closed: the starter, no Task 1-4")
        #expect(unfolded.shortcutRows(collapsed: [], openFolds: [key]).map(\.title) == ["Speed up checkout CI", "Task 1", "Task 2", "Task 3", "Task 4"])
        let presented = unfolded.presented(selected: nil, shortcuts: true)
        let rows = unfolded.shortcutRows(collapsed: [], openFolds: [])
        let badges = (presented.working + presented.done).filter { $0.accessory != SHSidebarRow.Accessory.none }
        #expect(badges.map(\.title) == rows.map(\.title), "the badges and ⌘1–9 name the same rows")
        #expect(badges.map(\.accessory) == [.shortcut("⌘1")])
    }

    @Test func aThreadAThreadStartedNestsFlatUnderTheTopOne() {
        let top = agent("Speed up checkout CI", .working, in: space)
        let middle = agent("Split slow UI tests", .working, in: remoteSpace, at: 20, from: (Self.thisMac, "MacBook Pro", top.id), dispatch: UUID())
        let bottom = agent("Shard UI tests", .working, in: space, at: 30, from: (Self.miniFleet, "Mac mini", middle.id), title: "Split slow UI tests", dispatch: UUID())
        let built = lists(source(local: [top, bottom], hosts: [host([middle])]))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Split slow UI tests", "Shard UI tests"])
        #expect(built.working.map(\.fleetNested) == [false, true, true], "one level, never a second indent")
        #expect(line(built.working[2]) == line(lists(source(local: [bottom])).working.first), "nothing of who started it: it is a thread")
    }

    @Test func aPinnedThreadOnAnotherMacStaysWherePinned() {
        let (sender, children, records) = self.sender(sending: [.running])
        var pins = SidebarPins()
        pins.pin(.remote(RemoteAgentRef(hostID: Self.miniLink, agentID: children[0].id)))
        let built = SidebarDerivation.lists(source(local: [sender], hosts: [host(children)], records: records), pins: pins)
        #expect(built.pinned.map(\.title) == ["Task 1"] && built.pinned.first?.fleetNested == false)
        #expect(built.working.map(\.title) == ["Speed up checkout CI"])
    }

    // MARK: Spaces style

    @Test func theSpacesTreeNestsNothing() {
        let (sender, children, records) = self.sender(sending: [.running])
        var source = source(local: [sender], hosts: [host(children)], records: records)
        source.hosts[0].state.spaces = [space]
        source.hosts[0].state.agents[0].spaceID = space.id
        let tree = SidebarDerivation.tree(source, options: SidebarTreeOptions())
        let rows = tree.projects.first?.rows ?? []
        #expect(Set(rows.map(\.title)) == ["Speed up checkout CI", "Task 1"])
        #expect(!rows.contains { $0.fleetNested })
    }

    @Test func theSpacesTreeHoldsWorkWithNoThreadYetInTheSendersSpace() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        let records = (0..<3).map { record(.waitingRoom, parent: sender.id, title: "Task \($0 + 1)", target: nil, host: nil, at: Double($0)) }
        let tree = SidebarDerivation.tree(source(local: [sender], records: records), options: SidebarTreeOptions())
        #expect(Set(tree.visibleRows(collapsed: []).map(\.title)) == ["Speed up checkout CI", "Task 1", "Task 2", "Task 3"])
        #expect(!tree.visibleRows(collapsed: []).contains { $0.fleetNested })
    }

    // MARK: Threads a thread on the same Mac started (agent_spawn)

    func started(_ name: String, by sender: Agent, depth: Int = 1, status: AgentStatus = .working, at: Double = 20) -> Agent {
        var child = agent(name, status, in: space, at: at)
        child.startedBy = StartedBy(agentID: sender.id, agentTitle: sender.name, at: at, depth: depth)
        return child
    }

    @Test func aThreadAThreadStartedHereNestsUnderItInActivityWorkingOrDone() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        let child = started("Split slow UI tests", by: sender)
        let grandchild = started("Shard UI tests", by: child, depth: 2, at: 21)
        let finished = started("Bump Swift tools", by: sender, status: .done, at: 22)
        let built = lists(source(local: [sender, child, grandchild, finished]), open: [SidebarSent.foldKey(.local(sender.id))])
        // A chain sits flat under its top, in the order it was started, finished or not.
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Split slow UI tests", "Shard UI tests", "Bump Swift tools"])
        #expect(built.working.map(\.fleetNested) == [false, true, true, true])
        #expect(built.done.isEmpty)
    }

    @Test func nestedSpaceFollowsTheImmediateStarterEvenWhenTheTreeIsFlat() {
        let other = Space(name: space.name, path: "/tmp/another-checkout")
        let root = agent("Review", .working, in: space)
        var child = started("Audit", by: root)
        child.spaceID = other.id
        var same = started("Verify", by: child, depth: 2, at: 21)
        same.spaceID = other.id
        same.worktreePath = "/tmp/verification"
        same.engine = .kestrel
        let back = started("Report", by: child, depth: 2, at: 22)
        var input = source(local: [root, child, same, back])
        input.local.spaces.append(other)
        let rows = lists(input, open: [SidebarSent.foldKey(.local(root.id))]).working
        #expect(rows.map(\.title) == ["Review", "Audit", "Verify", "Report"])
        #expect(rows.map { $0.context?.space } == [space.name, other.name, nil, space.name])
        #expect(rows.first { $0.title == "Verify" }?.context?.engine == "kestrel")
    }

    /// Space ids differ between Macs, so the repository decides; without one the project is shown rather than guessed.
    @Test(arguments: [("github.com/acme/web", "github.com/acme/web", true), ("github.com/acme/web", "github.com/acme/docs", false), (nil, nil, false)] as [(String?, String?, Bool)])
    func aChildOnAnotherMacHidesItsProjectOnlyForTheSameRepository(here: String?, there: String?, hidden: Bool) {
        let sender = agent("Speed up checkout CI", .working, in: space)
        var child = started("Split slow UI tests", by: sender)
        child.spaceID = remoteSpace.id
        var input = source(local: [sender], hosts: [host([child])])
        input.local.spaces[0].repoKey = here
        input.hosts[0].state.spaces[0].repoKey = there
        let rows = lists(input).working
        #expect(rows.map(\.title) == ["Speed up checkout CI", "Split slow UI tests"])
        #expect(rows.map { $0.context?.space } == [space.name, hidden ? nil : remoteSpace.name])
    }

    @Test func aThreadAThreadStartedOnAnotherHostNestsUnderItThere() {
        let sender = agent("Speed up checkout CI", .working, in: remoteSpace)
        var child = started("Split slow UI tests", by: sender)
        child.spaceID = remoteSpace.id
        let built = lists(source(local: [], hosts: [host([sender, child])]))
        #expect(built.working.map { $0.context?.space } == [remoteSpace.name, nil])
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Split slow UI tests"])
        #expect(built.working.last?.sentRoot == .remote(RemoteAgentRef(hostID: Self.miniLink, agentID: sender.id)))
    }

    @Test func aThreadStillNestsUnderItsStarterAfterEitherMovesToAnotherMac() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        let child = started("Split slow UI tests", by: sender)
        // The child moved to the mini; the starter stayed here. Then the other way round.
        var built = lists(source(local: [sender], hosts: [host([child])]))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Split slow UI tests"] && built.working.last?.fleetNested == true)
        built = lists(source(local: [child], hosts: [host([sender])]))
        #expect(built.working.map(\.title) == ["Speed up checkout CI", "Split slow UI tests"] && built.working.last?.fleetNested == true)
    }

    @Test func aThreadWhoseStarterIsGoneIsAThreadOfItsOwn() {
        let sender = agent("Speed up checkout CI", .working, in: space)
        let built = lists(source(local: [started("Split slow UI tests", by: sender)]))
        #expect(built.working.map(\.title) == ["Split slow UI tests"] && built.working.first?.fleetNested == false)
    }

    @Test func aUserThreadWaitingIsInItsSpaceWhenItWasStartedThere() {
        var waiting = record(.waitingRoom, parent: nil, title: "Rebuild search index", target: nil, host: nil, kind: .userThread)
        waiting.spaceID = space.id
        let tree = SidebarDerivation.tree(source(local: [], records: [waiting]), options: SidebarTreeOptions())
        #expect(tree.projects.first?.rows.map(\.title) == ["Rebuild search index"])
        #expect(tree.projects.first?.rows.first?.subtitle == .init("Auto, no Mac has room"))
    }

    // MARK: Rows

    @Test func aStartingRowIsNoShortcutAndNoPinTarget() {
        let waiting = record(.waitingRoom, parent: nil, title: "Rebuild search index", target: nil, host: nil, kind: .userThread)
        let built = SidebarDerivation.lists(source(local: [agent("Other", .working, in: space)], records: [waiting]))
            .presented(selected: nil, shortcuts: true)
        #expect(built.working.first { $0.id.dispatchID != nil }?.accessory == SHSidebarRow.Accessory.none, "no ⌘-digit")
        #expect(built.working.first { $0.id.dispatchID != nil }?.pinnable == false)
        #expect(PinnedThread(.dispatch(waiting.id)) == nil)
    }
}
