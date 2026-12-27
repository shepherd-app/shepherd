import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdSidebar

/// The sidebar on a client with no thread host of its own (the iPhone and iPad): every Mac it is paired with is a host, and the
/// pins, completions and seen generations are `FleetSidebarState`'s. The Mac's own derivation groups them.
@MainActor
struct SidebarPairedTests {
    private let studio = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    private let build = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!

    private func agent(_ name: String, _ status: AgentStatus = .idle, at: Double = 1) -> Agent {
        var agent = Agent(name: name, spaceID: SpaceID(), tabID: TabID(), paneID: PaneID(), status: status)
        agent.lastActiveAt = at
        return agent
    }

    private func lists(_ hosts: [SidebarSource.Host], state: FleetSidebarState = FleetSidebarState()) -> SidebarLists {
        SidebarDerivation.lists(SidebarPaired.source(hosts: hosts, state: state), pins: SidebarPaired.pins(state),
                                seen: SidebarPaired.seen(state))
    }

    @Test func threadContextUsesTheOwningMacAndNeverNamesReservedFolders() {
        var first = agent("First")
        first.engine = .kestrel
        var other = agent("Other")
        other.spaceID = first.spaceID
        let standalone = agent("Standalone")
        let rows = lists([
            .init(id: studio, name: "Studio", state: ShepherdState(spaces: [
                Space(id: first.spaceID, name: "Atlas", path: "/atlas"),
                Space(id: standalone.spaceID, name: "Internal", path: "/hidden", hidden: true, holdsThreads: true)
            ], agents: [first, standalone])),
            .init(id: build, name: "Build", state: ShepherdState(spaces: [
                Space(id: other.spaceID, name: "Payments", path: "/payments")
            ], agents: [other]))
        ]).recents
        #expect(rows.first { $0.title == "First" }?.context?.accessibilityValue == "Atlas, Kestrel")
        #expect(rows.first { $0.title == "Other" }?.context?.accessibilityValue == "Payments, Pi")
        #expect(rows.first { $0.title == "Standalone" }?.context?.accessibilityValue == "Pi")
    }

    @Test func iconChangesFollowTheOwnerEvenWhenTwoHostsReuseASpaceID() {
        let thread = agent("Release")
        let space = Space(id: thread.spaceID, name: "Ridge", path: "/ridge")
        var first = ShepherdState(spaces: [space], agents: [thread])
        var second = first
        first.sidebarIcons = [space.id.rawValue: Data([1])]
        second.sidebarIcons = [space.id.rawValue: Data([2])]
        func icons() -> [Data] {
            lists([.init(id: studio, name: "Studio", state: first), .init(id: build, name: "Build", state: second)])
                .recents.compactMap { $0.context?.icon }
        }
        #expect(Set(icons()) == Set([Data([1]), Data([2])]))
        first.sidebarIcons = nil
        #expect(icons() == [Data([2])])
    }

    @Test func groupsFollowTheMacsOrderAndRules() {
        var asking = agent("asks", .blocked, at: 5)
        asking.waitingOn = "Which database?"
        asking.waitingReason = "database?"
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [
            agent("idle", at: 1), asking, agent("running", .working, at: 4), agent("finished", .done, at: 3),
        ]))
        let result = lists([host])
        #expect(result.sections.map(\.section) == [.designs, .orchestrators, .automations, .needsYou, .working, .done, .pinned, .recents])
        #expect(result.needsYou.map(\.title) == ["asks"])
        #expect(result.working.map(\.title) == ["running"])
        #expect(result.done.map(\.title) == ["finished"])
        #expect(result.recents.map(\.title) == ["idle"])
        #expect(result.needsYou.first?.accessory == .reason("database?"))
        #expect(result.working.first?.accessory == .elapsed(since: Date(timeIntervalSince1970: 0.004)),
                "with one Mac paired a working thread ends with its time, as This Mac's do, not that Mac's name")
        #expect(result.recents.first?.accessory == SHSidebarRow.Accessory.none)
        #expect(result.done.first?.accessory == .age(since: Date(timeIntervalSince1970: 0.003)))
        let headers = result.presented(selected: nil, shortcuts: false).items(collapsed: [], showsProjects: false).compactMap { item -> String? in
            if case .header(let section, let count, _) = item { "\(section.title) \(count)" } else { nil }
        }
        #expect(headers == ["Needs you 1", "Working 1", "Done 1", "Recents 1"])
    }

    @Test func aPairedMacsStoppedThreadSaysSo() {
        var stopped = agent("stopped")
        stopped.harnessStopped = true
        let row = lists([SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [stopped]))]).recents.first
        #expect(row?.leading == .dot(.failed) && row?.accessory == .text("stopped", tone: .failed))
    }

    /// The touch sidebars (iPhone, iPhone Duo, iPad) list what the Mac lists, from the same derivation: a paired Mac's Projects (with
    /// their status), automations and threads come out in the same sections and order as the same state on This Mac.
    @Test func aPairedMacsSidebarHasTheMacsSectionsWithItsProjects() {
        let watch = Automation(name: "watch CI", prompt: "watch", cwd: "/tmp/acme-web", enabled: true,
                               trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")))
        let state = ShepherdState(agents: [agent("running", .working, at: 4), agent("idle", at: 1)], automations: [watch])
        var project = Project(name: "acme-web")
        project.tasks = [ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: "Ask", prompt: "p", phase: .waiting),
                         ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: "Build", prompt: "p", phase: .running)]
        let ref = LogicalProjectRef(home: .host(studio), id: project.id)
        let row = SidebarLogicalProject(ref: ref, project: project, page: ProjectPagePresentation(project), hostName: "Studio", selected: true)
        #expect(row.summary == "1 needs you" && row.needsYou && row.count == 2 && row.selected)

        func headers(_ lists: SidebarLists) -> [SidebarActivitySection] {
            lists.presented(selected: nil, shortcuts: false).items(collapsed: [], projects: [row], archivedProjectsShown: false)
                .compactMap { if case .header(let section, _, _) = $0 { section } else { nil } }
        }
        let paired = lists([SidebarSource.Host(id: studio, name: "Studio", state: state)])
        let mac = SidebarDerivation.lists(SidebarSource(local: state))
        #expect(headers(paired) == [.projects, .automations, .working, .recents])
        #expect(headers(paired) == headers(mac))
        let items = paired.presented(selected: nil, shortcuts: false).items(collapsed: [], projects: [row], archivedProjectsShown: false)
        #expect(items.contains(.project(row)), "each Project is a row of its own, not a Projects destination")
    }

    /// A paired Mac that pushes Project summaries (`logicalProjects.summaries.v1`, no full records) must not
    /// list the Project's workers or coordinator as ordinary threads — the summary's task rows and
    /// coordinator id name them (the phone bug: every Project worker in the main list).
    @Test func aPairedMacsSummarizedProjectNeverListsItsWorkersOrCoordinator() {
        let spaceID = SpaceID()
        let ordinary = agent("ordinary", at: 3)
        var worker = agent("Verify reverted withdrawals", .working, at: 2)
        worker.spaceID = spaceID
        var coordinator = agent("Sample App conversation", .blocked, at: 4)
        coordinator.spaceID = spaceID
        coordinator.waitingOn = "Which file first?"
        var project = Project(name: "Sample App")
        project.coordinatorAgentID = coordinator.id
        project.tasks = [ProjectTask(operationID: UUID(), workerAgentID: worker.id, spaceID: spaceID,
                                     title: "Verify reverted withdrawals", prompt: "p", phase: .running)]
        let full = ShepherdState(spaces: [Space(id: spaceID, name: "work", path: "/tmp/work")],
                                 agents: [ordinary, worker, coordinator], projects: [project])
        // Neither view lists the Project's threads; the summarized one is what a current host pushes.
        #expect(lists([SidebarSource.Host(id: studio, name: "Studio", state: full)]).all.map(\.title) == ["ordinary"])
        let summarized = full.withProjectSummaries
        #expect(summarized.projects.isEmpty && summarized.projectSummaries?.count == 1)
        let result = lists([SidebarSource.Host(id: studio, name: "Studio", state: summarized)])
        #expect(result.all.map(\.title) == ["ordinary"], "no worker or coordinator row through summaries")
        #expect(result.needsYou.isEmpty && result.working.isEmpty)
    }

    @Test func noRowNamesItsMacEvenWithTwoPaired() {
        let watch = Automation(name: "watch CI", prompt: "watch", cwd: "/tmp/acme-web", enabled: true,
                               trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")))
        let hosts = [
            SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [agent("running", .working, at: 4)],
                                                                            automations: [watch])),
            SidebarSource.Host(id: build, name: "build-01", state: ShepherdState(agents: [agent("idle", at: 1)],
                                                                                automations: [watch])),
        ]
        let result = lists(hosts)
        #expect(result.working.first?.accessory == .elapsed(since: Date(timeIntervalSince1970: 0.004)))
        #expect(result.recents.first?.accessory == SHSidebarRow.Accessory.none)
        let labels = (result.working + result.recents).map(\.accessibilityLabel)
        #expect(!labels.isEmpty && labels.allSatisfy { !$0.contains("Studio") && !$0.contains("build-01") })
        #expect(result.automationRows.map(\.name) == ["watch CI", "watch CI"], "automation names carry no Mac either")
    }

    @Test func markAllSeenMovesDoneToRecentsAndALaterCompletionComesBack() {
        let ref = FleetRef(host: studio, agent: AgentID(rawValue: "finished"))
        var finished = agent("finished", .done, at: 3)
        finished.id = ref.agent
        let fleet = FleetHost(id: studio, name: "Studio", address: "127.0.0.1", port: 1, phase: .connected,
                              state: ShepherdState(agents: [finished]))
        var state = FleetSidebarState()
        state.reconcile([fleet], sessions: [:])
        let host = SidebarSource.Host(id: studio, name: "Studio", state: fleet.state)
        #expect(lists([host], state: state).done.map(\.title) == ["finished"])
        state.markSeen([ref])
        let seen = lists([host], state: state)
        #expect(seen.done.isEmpty)
        #expect(seen.recents.map(\.title) == ["finished"])
    }

    @Test func pinsKeepTheirOrderAndTheirThreadLeavesItsGroup() {
        let first = agent("first", .working, at: 2), second = agent("second", at: 1)
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [first, second]))
        var state = FleetSidebarState()
        state.pin(FleetRef(host: studio, agent: second.id))
        state.pin(FleetRef(host: studio, agent: first.id))
        let result = lists([host], state: state)
        #expect(result.pinned.map(\.title) == ["second", "first"], "oldest pin first, whatever the status")
        #expect(result.working.isEmpty && result.recents.isEmpty)
        #expect(result.pinned.allSatisfy { $0.pinned })
    }

    @Test func aThreadOnAnOfflineHostStaysInRecentsDimmed() {
        let host = SidebarSource.Host(id: build, name: "build-01", state: ShepherdState(agents: [agent("busy", .working)]), offline: true)
        let result = lists([host])
        #expect(result.working.isEmpty)
        #expect(result.recents.map(\.title) == ["busy"])
        #expect(result.recents.first?.offline == true)
    }

    @Test func aThreadAThreadStartedNestsUnderItsSenderWhileItWorks() {
        let sender = agent("sender", .working, at: 5)
        var sent = agent("sent", .working, at: 6)
        sent.startedBy = StartedBy(agentID: sender.id, agentTitle: "sender", at: 10, depth: 1)
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [sender, sent]))
        let result = lists([host])
        #expect(result.working.map(\.title) == ["sender", "sent"])
        #expect(result.working.map(\.fleetNested) == [false, true])
        let headers = result.presented(selected: nil, shortcuts: false).items(collapsed: [], showsProjects: false)
        #expect(headers.first == .header(.working, count: 1, collapsed: false), "a nested thread is counted with its sender")
    }

    /// The row shows "Awaiting review" where its own thread is only done, so VoiceOver must say it too.
    @Test func anOrchestratorsThreadsNestUnderItAndSayHowTheirWorkStands() throws {
        var lead = agent("lead", .done, at: 5), sent = agent("sent", .done, at: 6)
        let now = Date(timeIntervalSince1970: 1)
        var record = OrchestratorLead()
        let id = try record.add(.init(title: "Fix", brief: "Do it", spaceID: SpaceID()), at: now)
        let claimed = record.claim(id, thread: sent.id, branch: "fix", at: now)
        #expect(claimed)
        record.turnEnded(sent.id, text: "Opened it", pullRequest: .init(number: 4, url: "u", merged: false), at: now)
        lead.orchestrator = record
        sent.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: 10, depth: 1)
        let result = lists([SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [lead, sent]))])
        #expect(result.orchestrators.map(\.title) == ["lead", "sent"])
        #expect(result.orchestrators.map { $0.subtitle?.text } == ["1 awaiting review", "Awaiting review · #4"])
        #expect(result.orchestrators.allSatisfy { $0.accessibilityLabel.contains($0.subtitle?.text ?? "nothing") })
        #expect(result.done.isEmpty && result.recents.isEmpty, "listed once")
        #expect(result.dispatchedByOrchestrators == [result.orchestrators[1].id])
    }

    @Test func anOrchestratorsWorkSaysWhatIsYoursAndNeverClaimsAReviewWithoutAPullRequest() throws {
        let now = Date(timeIntervalSince1970: 1)
        var record = OrchestratorLead()
        let threads = (0..<3).map { _ in AgentID() }
        for (index, thread) in threads.enumerated() {
            try record.add(.init(title: "W", brief: "Do it", spaceID: SpaceID()), at: now)
            let claimed = record.claim(index + 1, thread: thread, branch: "b", at: now)
            #expect(claimed)
        }
        record.needsPerson(threads[0], "Which address?", tellLead: false, at: now)
        record.turnEnded(threads[1], text: "Nothing to commit", pullRequest: nil, at: now)
        #expect(SidebarDerivation.summary(record, agents: []) == ["1 needs you", "1 no PR", "1 working"])
        func outcome(_ id: Int) throws -> (text: String, tone: SHSidebarRow.Subtitle.Tone)? {
            SidebarDerivation.outcome(try #require(record[id]), stage: record.reviewStage(for: id, agents: []))
        }
        #expect(try outcome(1)?.text == "Needs you")
        #expect(try outcome(1)?.tone == .attention)
        #expect(try outcome(2)?.text == "No PR")
        #expect(try outcome(3) == nil)
        _ = record.stop(at: now)
        #expect(SidebarDerivation.summary(record, agents: []) == ["Stopped", "1 needs you"], "a stop hides nothing that is yours")
    }

    @Test func reviewRequiresALiveReviewerOnThisHostAndHead() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("Lead"), a = agent("A", .done), b = agent("B", .done), reader = agent("Reader", .working)
        let origin = StartedBy(agentID: lead.id, agentTitle: lead.name, at: 10, depth: 1)
        a.startedBy = origin
        b.startedBy = origin
        reader.startedBy = origin
        var record = OrchestratorLead()
        for child in [a, b, reader] {
            let id = try record.add(.init(title: child.name, brief: "Work", spaceID: lead.spaceID,
                                          reviews: child.id == reader.id ? 1 : nil), at: now)
            _ = record.claim(id, thread: child.id, branch: child.name, at: now)
            _ = record.started(id, thread: child.id, model: nil)
            if child.id != reader.id {
                record.turnEnded(child.id, text: "Ready", pullRequest: .init(number: id, url: child.name, merged: false, head: "abc"), at: now)
            }
        }
        func paired(_ record: OrchestratorLead, offline: Bool = false) -> [SidebarListRow] {
            lead.orchestrator = record
            let state = ShepherdState(agents: [lead, a, b, reader])
            return lists([.init(id: studio, name: "Studio", state: state, offline: offline)]).all
        }
        let rows = paired(record)
        let parent = try #require(rows.first { $0.title == "Lead" })
        #expect(parent.displayedSubtitle?.text == "1 awaiting review")
        #expect(parent.help.contains("1 awaiting review, 1 reviewing, 1 working"))
        #expect(parent.accessibilityLabel.contains("1 awaiting review, 1 reviewing, 1 working"))
        #expect(rows.first { $0.title == "A" }?.displayedSubtitle?.text == "Reviewing · #1")
        #expect(rows.first { $0.title == "B" }?.displayedSubtitle?.text == "Awaiting review · #2")
        let local = SidebarDerivation.lists(SidebarSource(local: ShepherdState(agents: [lead, a, b, reader])))
        #expect(local.orchestrators.first { $0.title == "A" }?.displayedSubtitle?.text == "Reviewing · #1")
        var quiet = record
        quiet.quiet(reader.id, minutes: 20, at: now)
        var changed = record
        changed.pullRequestSeen(a.id, .init(number: 1, url: "A", merged: false, head: "def"), at: now)
        for stale in [paired(quiet), paired(changed), paired(record, offline: true)] {
            #expect(stale.first { $0.title == "A" }?.displayedSubtitle?.text == "Awaiting review · #1")
            #expect(stale.first { $0.title == "Lead" }?.displayedSubtitle?.text == "2 awaiting review")
        }
    }

    @Test func reviewDecisionsAndChecksReachTheRowWithoutRepeatingItsBadge() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("Lead"), child = agent("Change", .done)
        child.startedBy = StartedBy(agentID: lead.id, agentTitle: "Lead", at: 1, depth: 1)
        var record = OrchestratorLead()
        let id = try record.add(.init(title: "Change", brief: "Work", spaceID: lead.spaceID), at: now)
        _ = record.claim(id, thread: child.id, branch: "change", at: now)
        var pull = OrchestratorPullRequest(number: 1234, url: "u", merged: false, head: "abc", checks: .passed, availability: .open)
        record.turnEnded(child.id, text: "Opened", pullRequest: pull, at: now)
        func check(_ title: String) throws {
            lead.orchestrator = record
            let link = SidebarPullRequest(badge: .init("#1234", color: .sh.running), line: "Pull request #1234")
            let source = SidebarSource(local: ShepherdState(agents: [lead, child]), pullRequests: [child.id: link])
            let rows = SidebarDerivation.lists(source).orchestrators
            let row = try #require(rows.first { $0.title == "Change" })
            #expect(row.displayedSubtitle?.text == title)
            #expect(row.pullRequest == link.badge)
            #expect(row.displayedSubtitle?.ownLine == true)
            for words in [row.help, row.accessibilityLabel] {
                #expect(words.contains(title))
                #expect(words.components(separatedBy: "#1234").count == 2)
            }
            #expect(rows.first?.subtitle?.text == "1 " + title.lowercased())
        }
        for (action, title) in [(OrchestratorReviewMark.Action.changesRequested, "Changes requested"),
                                (.verifying, "Verifying"), (.readyToMerge, "Ready to merge")] {
            try record.markReview(id, head: "abc", action: action, evidence: "Reviewed", proof: .github, at: now)
            try check(title)
        }
        pull.head = "def"
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Awaiting review")
        pull.checks = .failed
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Checks failed")
        pull.merged = true
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Merged")
    }

    @Test func completionsAreTheOnesFleetStateObserved() {
        let ref = FleetRef(host: studio, agent: AgentID(rawValue: "done"))
        var done = agent("done", .done, at: 9)
        done.id = ref.agent
        let fleet = FleetHost(id: studio, name: "Studio", address: "127.0.0.1", port: 1, phase: .connected, state: ShepherdState(agents: [done]))
        var state = FleetSidebarState()
        state.reconcile([fleet], sessions: [:])
        let completions = SidebarPaired.completions(state)
        #expect(completions[.remote(RemoteAgentRef(hostID: studio, agentID: ref.agent))]?.finished == true)
        #expect(SidebarPaired.seen(state).isEmpty)
        state.markSeen([ref])
        #expect(SidebarPaired.seen(state).count == 1)
    }
}
