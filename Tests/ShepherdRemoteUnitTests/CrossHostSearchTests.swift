import Foundation
import Testing
import ShepherdCore
@testable import ShepherdRemote

/// Search across hosts: title ranking, highlighting, snippets, which agents are asked, the
/// derived rows, and the bounded fan-out.
@Suite("Cross-host search")
struct CrossHostSearchTests {
    static let studio = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let build = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    static let laptop = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!

    static func target(_ agent: String, _ title: String, host: UUID = studio, status: AgentStatus = .idle,
                       space: String? = "Shepherd", online: Bool = true, searchable: Bool = true) -> SearchTarget {
        let name = host == studio ? "Studio" : host == build ? "build-01" : "MacBook Air"
        return SearchTarget(host: host, hostName: name, agent: AgentID(rawValue: agent), title: title, status: status,
                            space: space, online: online, searchable: searchable && online)
    }

    static let targets = [
        target("a", "Dock review pane", status: .blocked),
        target("b", "Plan shepherd extensions", status: .working),
        target("c", "Fix remote subagent deletion", space: "orbit"),
        target("d", "Fix terminal output buffer", host: build),
        target("e", "Review old notes", host: laptop, online: false),
    ]

    static let hosts = [
        SearchHost(id: studio, name: "Studio", online: true, searchable: true, agentCount: 3),
        SearchHost(id: build, name: "build-01", online: true, searchable: true, agentCount: 1),
        SearchHost(id: laptop, name: "MacBook Air", online: false, searchable: false, agentCount: 1),
    ]

    private static func prepared(_ query: String, targets: [SearchTarget] = CrossHostSearchTests.targets,
                                 hosts: [SearchHost] = CrossHostSearchTests.hosts) -> CrossHostSearch.Prepared {
        CrossHostSearch.Prepared(query, targets: targets, hosts: hosts)
    }

    // MARK: Ranking and highlighting

    @Test(arguments: [
        ("dock", "Dock review pane", 0),
        ("rev", "Dock review pane", 1),
        ("view", "Dock review pane", 2),
        ("drp", "Dock review pane", 3),
        ("zebra", "Dock review pane", nil),
        ("output", "Fix terminal output-buffer", 1),
    ] as [(String, String, Int?)])
    func titlesRankPrefixThenWordThenSubstringThenSubsequence(query: String, title: String, rank: Int?) {
        #expect(CrossHostSearch.rank(query: query, in: title) == rank)
    }

    @Test func everyOccurrenceIsHighlightedWhateverItsCase() {
        let segments = CrossHostSearch.segments("Review the REVIEW pane", highlighting: "review")
        #expect(segments == [
            SearchSegment("Review", highlighted: true), SearchSegment(" the "),
            SearchSegment("REVIEW", highlighted: true), SearchSegment(" pane"),
        ])
        #expect(CrossHostSearch.segments("no match", highlighting: "x") == [SearchSegment("no match")])
        #expect(CrossHostSearch.segments("", highlighting: "x").isEmpty)
    }

    @Test(arguments: [
        ("…the funnel rows can't\n  be joined…", "“…the funnel rows can't be joined…”"),
        ("plain text", "“…plain text…”"),
        ("  …  ", ""),
    ])
    func snippetsAreOneQuotedLineElidedAtBothEnds(raw: String, shown: String) {
        #expect(CrossHostSearch.snippet(raw) == shown)
    }

    // MARK: Which threads match, and which are asked

    @Test func titleMatchesComeBestFirstThenBySpaceOrHost() {
        let titles = CrossHostSearch.threadMatches("review", in: Self.targets).map(\.agent.rawValue)
        // "Review old notes" is a prefix match; "Dock review pane" a word prefix.
        #expect(titles == ["e", "a"])
        let byHost = CrossHostSearch.threadMatches("build-01", in: Self.targets).map(\.agent.rawValue)
        #expect(byHost == ["d"])
        #expect(CrossHostSearch.threadMatches("  ", in: Self.targets).isEmpty)
    }

    @Test func conversationsAreAskedOnlyOnSearchableHostsForLongQueriesAndNeverForTitleMatches() {
        #expect(Self.prepared("re").contentTargets.isEmpty)
        let asked = Self.prepared("review").contentTargets.map(\.agent.rawValue)
        #expect(asked == ["b", "c", "d"])
    }

    // MARK: Rows

    @Test func resultsListTitleMatchesThenSnippetsInTheHostsOrder() {
        let outcomes: [SearchTarget.ID: SearchOutcome] = [
            Self.targets[3].id: .found(snippet: "…a review of the buffer…"),
            Self.targets[1].id: .found(snippet: "…review the extension points…"),
            Self.targets[2].id: SearchOutcome.none,
        ]
        let results = Self.prepared("review").results(outcomes: outcomes)
        #expect(results.sections.map(\.kind) == [.threads, .conversations])
        #expect(results.sections[0].rows.map(\.target.agent.rawValue) == ["e", "a"])
        // Answers landed out of order; rows keep the hosts' order.
        #expect(results.sections[1].rows.map(\.target.agent.rawValue) == ["b", "d"])
        #expect(results.sections[1].rows[0].detail.contains(SearchSegment("review", highlighted: true)))
        #expect(results.sections[0].rows[1].detail.map(\.text).joined() == "Needs you · Shepherd")
        #expect(results.progress == SearchProgress(searched: 3, total: 3))
        #expect(results.notices == ["MacBook Air is offline · its conversations weren’t searched"])
    }

    @Test func contextMatchesAreNotRepeatedAsConversationsOrCountedInProgress() {
        let targets = [
            Self.target("space", "Other work", space: "build-01"),
            Self.target("host", "Other work", host: Self.build),
            Self.target("title", "build-01 notes"),
            Self.target("content", "Other work"),
            Self.target("offline", "Other work", host: Self.laptop, online: false),
        ]
        let outcomes = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, SearchOutcome.found(snippet: "build-01")) })
        let results = Self.prepared("  build-01  ", targets: targets).results(outcomes: outcomes)
        #expect(results.sections.map(\.kind) == [.threads, .conversations])
        #expect(results.sections[0].rows.map(\.target.agent.rawValue) == ["title", "space", "host"])
        #expect(results.sections[1].rows.map(\.target.agent.rawValue) == ["content"])
        #expect(results.progress == SearchProgress(searched: 1, total: 1))
        #expect(Self.prepared("build-01", targets: targets).contentTargets.map(\.id) == [targets[3].id])
    }

    @Test func aHostThatFailedIsNamedOnceAndItsProgressCompletes() {
        var build = Self.hosts
        build[2].agentCount = 0
        let outcomes: [SearchTarget.ID: SearchOutcome] = [Self.targets[3].id: .failed("request timed out")]
        let results = Self.prepared("review", hosts: build).results(outcomes: outcomes)
        #expect(results.progress == SearchProgress(searched: 1, total: 3))
        #expect(results.progress.isSearching)
        #expect(results.notices == ["build-01 couldn’t search: request timed out"])
    }

    @Test func shortQueriesMatchTitlesOnlyAndNameNoHost() {
        let results = Self.prepared("fi").results(outcomes: [:])
        #expect(results.sections.map(\.kind) == [.threads])
        #expect(results.progress == SearchProgress())
        #expect(results.notices.isEmpty)
        #expect(Self.prepared("").results(outcomes: [:]) == .empty)
    }

    @Test func anOldHostIsAskedToUpdate() {
        let hosts = [SearchHost(id: Self.build, name: "build-01", online: true, searchable: false, agentCount: 1)]
        let targets = [Self.target("d", "Fix terminal output buffer", host: Self.build, searchable: false)]
        let results = Self.prepared("buffer", targets: targets, hosts: hosts).results(outcomes: [:])
        #expect(results.notices == ["Update Shepherd on build-01 to search its conversations"])
        #expect(results.progress.total == 0)
    }

    @Test func preparationFreezesMetadataAndFailuresUseTargetOrderNotArrivalOrder() {
        var targets = Self.targets
        var hosts = Self.hosts
        let prepared = CrossHostSearch.Prepared(" review ", targets: targets, hosts: hosts)
        targets.reverse()
        targets[0].title = "Changed after preparation"
        hosts[0].name = "Renamed host"
        hosts[0].online = false
        #expect(prepared.query == "review")
        #expect(prepared.contentTargets.map(\.agent.rawValue) == ["b", "c", "d"])
        var outcomes: [SearchTarget.ID: SearchOutcome] = [Self.targets[2].id: .failed("second")]
        #expect(prepared.results(outcomes: outcomes).notices.first == "Studio couldn’t search: second")
        outcomes[Self.targets[1].id] = .failed("first")
        outcomes[Self.targets[3].id] = .found(snippet: "a REVIEW of the buffer")
        let results = prepared.results(outcomes: outcomes)
        #expect(results.sections[0].rows.map(\.target.agent.rawValue) == ["e", "a"])
        #expect(results.sections[0].rows[0].title.map(\.text).joined() == "Review old notes")
        #expect(results.sections[1].rows.map(\.target.agent.rawValue) == ["d"])
        #expect(results.sections[1].rows[0].detail.contains(SearchSegment("REVIEW", highlighted: true)))
        #expect(results.progress == SearchProgress(searched: 3, total: 3))
        #expect(results.notices == ["Studio couldn’t search: first", "MacBook Air is offline · its conversations weren’t searched"])
    }

    // MARK: Fan-out

    actor Recorder {
        var inFlight: [UUID: Int] = [:]
        var peak: [UUID: Int] = [:]
        var asked: [String] = []

        func enter(_ target: SearchTarget) {
            inFlight[target.host, default: 0] += 1
            peak[target.host] = max(peak[target.host] ?? 0, inFlight[target.host]!)
            asked.append(target.agent.rawValue)
        }

        func leave(_ target: SearchTarget) { inFlight[target.host, default: 0] -= 1 }
    }

    @MainActor final class Delivered {
        var outcomes: [SearchTarget.ID: SearchOutcome] = [:]
        var count = 0
    }

    static func many(_ count: Int, host: UUID) -> [SearchTarget] {
        (0..<count).map { target("\(host == studio ? "s" : "b")\($0)", "Thread \($0)", host: host) }
    }

    @Test @MainActor func eachHostHasAtMostItsLimitInFlightAndEveryAgentIsAnsweredOnce() async {
        let recorder = Recorder()
        let delivered = Delivered()
        let targets = Self.many(8, host: Self.studio) + Self.many(5, host: Self.build)
        await CrossHostSearch.fanOut(targets, perHost: 2, search: { target in
            await recorder.enter(target)
            await Task.yield()
            await recorder.leave(target)
            return target.agent.rawValue.hasSuffix("3") ? "…match…" : nil
        }, deliver: { id, outcome in
            delivered.outcomes[id] = outcome
            delivered.count += 1
        })
        #expect(delivered.count == targets.count)
        #expect(Set(delivered.outcomes.keys) == Set(targets.map(\.id)))
        #expect(await recorder.peak.values.allSatisfy { $0 <= 2 })
        #expect(delivered.outcomes[targets[3].id] == .found(snippet: "…match…"))
        #expect(delivered.outcomes[targets[0].id] == SearchOutcome.none)
    }

    struct Refused: Error, CustomStringConvertible {
        var description: String { "update required" }
    }

    @Test @MainActor func aFailingHostStopsBeingAskedWhileOthersContinue() async {
        let recorder = Recorder()
        let delivered = Delivered()
        let targets = Self.many(4, host: Self.build) + Self.many(3, host: Self.studio)
        await CrossHostSearch.fanOut(targets, perHost: 1, search: { target in
            await recorder.enter(target)
            await recorder.leave(target)
            if target.host == Self.build { throw Refused() }
            return nil
        }, deliver: { id, outcome in
            delivered.outcomes[id] = outcome
            delivered.count += 1
        })
        let asked = await recorder.asked
        #expect(asked.filter { $0.hasPrefix("b") } == ["b0"])
        #expect(asked.filter { $0.hasPrefix("s") }.count == 3)
        #expect(delivered.count == targets.count)
        for target in targets where target.host == Self.build {
            #expect(delivered.outcomes[target.id] == .failed("update required"))
        }
    }

    @Test @MainActor func aCancelledSearchDeliversNothing() async {
        let delivered = Delivered()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await CrossHostSearch.fanOut(Self.many(3, host: Self.studio), search: { _ in "…x…" },
                                         deliver: { _, _ in delivered.count += 1 })
        }
        await task.value
        #expect(delivered.count == 0)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func sixteenThreadsAreAskedAtOnceOnEachHostAndNoMore() async {
        let studio = HeldRequests(), build = HeldRequests()
        let delivered = Delivered()
        let targets = Self.many(40, host: Self.studio) + Self.many(20, host: Self.build)
        let search = Task {
            await CrossHostSearch.fanOut(targets, search: { target in
                try await (target.host == Self.studio ? studio : build).hold(target.agent.rawValue)
                return "…\(target.agent.rawValue)…"
            }, deliver: { id, outcome in
                delivered.outcomes[id] = outcome
                delivered.count += 1
            })
        }
        for (host, name, count) in [(studio, "s", 40), (build, "b", 20)] {
            await host.waitUntilHolding(16)
            #expect(await Set(host.asked) == Set((0..<16).map { "\(name)\($0)" }))
            // The newest answers first, and each answer lets one more in.
            for index in (16..<count) {
                await host.answer("\(name)\(index - 1)")
                await host.waitUntilHolding(16)
            }
            for index in 0..<count { await host.answer("\(name)\(index)") }
        }
        await search.value
        #expect(await studio.peak == 16)
        #expect(await build.peak == 16)
        #expect(delivered.count == targets.count)
        // Whatever the order of the answers, the rows are in the hosts' order.
        let rows = Self.prepared("zebra", targets: targets).results(outcomes: delivered.outcomes).rows
        #expect(rows.map(\.target) == targets.map(\.id))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func aNewQueryFreesEveryRequestOfTheOldOne() async {
        let host = HeldRequests()
        let delivered = Delivered()
        let search = Task {
            await CrossHostSearch.fanOut(Self.many(40, host: Self.studio), search: { target in
                try await host.hold(target.agent.rawValue)
                return nil
            }, deliver: { _, _ in delivered.count += 1 })
        }
        await host.waitUntilHolding(16)
        search.cancel()
        await search.value
        #expect(await host.held == 0)
        #expect(await host.asked.count == 16)
        #expect(delivered.count == 0)
    }
}
