import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

/// Groups (Settings ▸ Experiments ▸ Thread groups): a group's threads leave the status groups for its row, from every Mac; one that
/// asks you is in Needs you too; pinning one of them pins the group.
@Suite("Sidebar thread groups")
@MainActor
struct SidebarGroupsTests {
    private let space = Fixture.space("shepherd")
    private let host = UUID()
    private let launch = ThreadGroup(id: "launch", name: "Checkout launch")

    private func agent(_ name: String, status: AgentStatus = .idle, at: Double, group: ThreadGroup? = nil) -> Agent {
        var agent = Fixture.agent(name, in: space).agent
        agent.status = status
        agent.lastActiveAt = at
        agent.group = group
        if status == .blocked { agent.waitingOn = "Which window?" }
        return agent
    }

    private func derive(_ local: [Agent], remote: [Agent] = [], pins: [PinnedThread] = [], on: Bool = true,
                        seen: [SidebarRowID: Int] = [:]) -> SidebarLists {
        var source = SidebarSource(local: ShepherdState(spaces: [space], agents: local),
                                   hosts: remote.isEmpty ? [] : [SidebarSource.Host(id: host, name: "mini",
                                                                                    state: ShepherdState(spaces: [space], agents: remote))])
        source.threadGroups = on
        return SidebarDerivation.lists(source, pins: SidebarPins(pins), seen: seen)
    }

    @Test func offTheGroupIsKeptAndNotShown() {
        let lists = derive([agent("ci", status: .working, at: 3, group: launch), agent("notes", at: 2, group: launch)], on: false)
        #expect(lists.groups.isEmpty)
        #expect(lists.working.map(\.title) == ["ci"])
        #expect(lists.recents.map(\.title) == ["notes"])
    }

    /// Threads on two Macs share the group by its id; the one asking you leads it and is in Needs you too, saying its group.
    @Test func aGroupGathersItsThreadsFromEveryMac() {
        let lists = derive([agent("ci", status: .working, at: 5, group: launch), agent("other", at: 4)],
                           remote: [agent("window", status: .blocked, at: 3, group: launch), agent("notes", at: 1, group: launch)])
        #expect(lists.groups.map(\.name) == ["Checkout launch"])
        #expect(lists.groups.first?.rows.map(\.title) == ["window", "ci", "notes"])
        #expect(lists.groups.first?.word == "1 asks you")
        #expect(lists.groups.first?.rows.allSatisfy(\.groupMember) == true)
        #expect(lists.groups.first?.rows.first { $0.title == "ci" }?.accessory == .text("Working"))
        #expect(lists.needsYou.map(\.title) == ["window"])
        #expect(lists.needsYou.first?.subtitle?.text == "In Checkout launch")
        #expect(lists.working.isEmpty)
        #expect(lists.recents.map(\.title) == ["other"])
    }

    /// A group's threads say their space only when the group spans more than one.
    @Test func aGroupNamesItsThreadsSpacesOnlyWhenTheyDiffer() {
        let docs = Fixture.space("docs-site")
        var notes = Fixture.agent("notes", in: docs).agent
        notes.lastActiveAt = 1
        notes.group = launch
        let ci = agent("ci", at: 2, group: launch)
        var source = SidebarSource(local: ShepherdState(spaces: [space, docs], agents: [ci, notes]))
        source.threadGroups = true
        #expect(SidebarDerivation.lists(source).groups.first?.rows.map(\.subtitle?.text) == ["shepherd", "docs-site"])
        #expect(derive([ci, agent("tests", at: 1, group: launch)]).groups.first?.rows.allSatisfy { $0.subtitle == nil } == true)
    }

    /// Pinning one thread pins its group: the whole group is in Pinned, and its question is in Needs you too (GroupsB-pinned).
    @Test func pinningAThreadPinsItsGroup() {
        let ci = agent("ci", status: .working, at: 5, group: launch)
        let window = agent("window", status: .blocked, at: 3, group: launch)
        let lists = derive([ci, window, agent("other", at: 1)], pins: [.local(ci.id)])
        #expect(lists.groups.isEmpty)
        #expect(lists.pinnedGroups.map(\.name) == ["Checkout launch"])
        #expect(lists.pinned.isEmpty)
        #expect(lists.needsYou.map(\.title) == ["window"])
        #expect(lists.supervisionQueues.needingYou == [.local(window.id)])
    }

    /// A finished thread in a group reads Done until it is opened, and Review Next still finds it; grouped threads take no digit.
    @Test func aGroupsDoneThreadIsReviewedAndTakesNoDigit() {
        var notes = agent("notes", status: .done, at: 4, group: launch)
        notes.completedAt = 4
        let recent = agent("recent", at: 2)
        let lists = derive([notes, recent])
        let row = try? #require(lists.groups.first?.rows.first)
        #expect(row?.section == .done)
        #expect(lists.supervisionQueues.needingYou == [.local(notes.id)])
        #expect(lists.shortcutRows.map(\.title) == ["recent"])
        let seen = derive([notes, recent], seen: [.local(notes.id): row?.completion ?? 0])
        #expect(seen.groups.first?.rows.first?.section == .recents)
        #expect(seen.supervisionQueues.needingYou.isEmpty)
    }

    /// Groups come before Working; a folded group keeps its row; a thread under its group and its Needs you row are two items.
    @Test func groupsAreListedBeforeWorkingAndFold() {
        let window = agent("window", status: .blocked, at: 3, group: launch)
        let lists = derive([window, agent("ci", status: .working, at: 2, group: launch), agent("solo", status: .working, at: 1)])
        let items = lists.items(collapsed: [], showsProjects: false)
        let headers = items.compactMap { item -> SidebarActivitySection? in if case .header(let section, _, _) = item { section } else { nil } }
        #expect(headers == [.needsYou, .groups, .working])
        #expect(Set(items.map(\.id)).count == items.count)
        let group = try? #require(lists.groups.first)
        let folded = lists.items(collapsed: [], openRunGroups: [group?.foldKey ?? ""], showsProjects: false)
        #expect(folded.count == items.count - 2)
        #expect(folded.contains { if case .group(_, let open) = $0 { !open } else { false } })
    }
}
