import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Which actions in the Changes pane ask the host for the overview: it costs a dozen git processes, and the diff's
/// options (Hide whitespace, Load full files) never change it.
@Suite("Changes overview requests", .mainActorExclusive)
@MainActor
struct ChangesOverviewRequestTests {
    @Test func anOptionToggleLoadsTheListAloneAndRefreshLoadsBoth() async throws {
        let (app, vm, session, engine) = try await openedReview()
        defer { app.stop() }
        try await settle(session)
        #expect(engine.lists == 1 && engine.overviews == 1)

        vm.setChangesOptions(session, ChangesOptions(ignoreWhitespace: true))
        try await settle(session)
        #expect(engine.lists == 2 && engine.overviews == 1, "Hide whitespace")

        vm.setChangesOptions(session, ChangesOptions(ignoreWhitespace: true, fullFiles: true))
        try await settle(session)
        #expect(engine.lists == 3 && engine.overviews == 1, "Load full files")

        vm.reloadReview(session, reference: nil)
        try await settle(session)
        #expect(engine.lists == 4 && engine.overviews == 2, "Refresh")

        // As the scope menu does: what the reader picked is not put back to the default.
        session.scopeChosen = true
        vm.setChangesScope(session, .staged)
        try await settle(session)
        #expect(engine.lists == 5 && engine.overviews == 3, "a scope change")
    }

    @Test func aWrongFirstScopeIsCorrectedWithoutASecondOverview() async throws {
        let (app, _, session, engine) = try await openedReview(defaultScope: .staged)
        defer { app.stop() }
        try await eventuallyOnMain("the overview's scope to load") { session.list?.scope == .staged }
        try await settle(session)
        #expect(engine.lists == 2 && engine.overviews == 1)
    }

    @Test func aToggleWithNoOverviewHeldAsksForOne() async throws {
        let (app, vm, session, engine) = try await openedReview(failingOverviews: 1)
        defer { app.stop() }
        try await settle(session)
        #expect(session.overview == nil && engine.overviews == 1)

        vm.setChangesOptions(session, ChangesOptions(ignoreWhitespace: true))
        try await settle(session)
        #expect(session.overview != nil && engine.lists == 2 && engine.overviews == 2)
    }

    /// Refresh's overview is still on its way when an option changes: it lands.
    @Test func aToggleLeavesAnOverviewOnItsWayToLand() async throws {
        let (app, vm, session, engine) = try await openedReview()
        defer { app.stop() }
        try await settle(session)
        engine.holds = true
        vm.reloadReview(session, reference: nil)
        try await eventuallyOnMain("the overview request") { engine.held != nil }
        let refresh = try #require(session.overviewTask)

        vm.setChangesOptions(session, ChangesOptions(ignoreWhitespace: true))
        try await eventuallyOnMain("the diff to load") { !session.isLoading }
        #expect(session.overview?.branch == "overview 1" && engine.overviews == 2)
        engine.release()
        await refresh.value
        #expect(session.overview?.branch == "overview 2")
    }

    /// A review pointed at another folder never keeps the last one's overview.
    @Test func anotherFolderAsksForItsOwnOverview() async throws {
        let (app, vm, session, engine) = try await openedReview()
        defer { app.stop() }
        try await settle(session)

        vm.beginReview(agentID: session.agentID, cwd: app.dir.appendingPathComponent("other").path, reference: nil)
        #expect(session.overview == nil)
        vm.setChangesOptions(session, ChangesOptions(ignoreWhitespace: true))
        try await settle(session)
        #expect(session.overview?.branch == "overview \(engine.overviews)" && engine.overviews > 1)
    }

    /// A review open on an engine that counts; the caller stops the harness.
    private func openedReview(defaultScope: ChangesScope = .uncommitted, failingOverviews: Int = 0) async throws
        -> (AppHarness, ShepherdViewModel, ReviewSession, CountingEngine) {
        let app = try AppHarness()
        do {
            let space = Fixture.space(path: app.dir.path)
            let agent = Fixture.agent(in: space)
            let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
            let counting = CountingEngine(defaultScope: defaultScope, failing: failingOverviews)
            vm.changesEngineOverride = { _, _ in counting.engine }
            vm.openReview(agentID: agent.agent.id, path: nil)
            return (app, vm, try #require(vm.reviewSessions.values.first), counting)
        } catch {
            app.stop()
            throw error
        }
    }

    /// Every request the last action made has been answered.
    private func settle(_ session: ReviewSession) async throws {
        await session.overviewTask?.value
        try await eventuallyOnMain("the review to load") { !session.isLoading }
        await session.overviewTask?.value
    }
}

/// Counts what the pane asks for. Each overview names its request as the branch.
@MainActor
private final class CountingEngine {
    private(set) var lists = 0
    private(set) var overviews = 0
    var holds = false
    private(set) var held: CheckedContinuation<Void, Never>?
    private let defaultScope: ChangesScope
    private let failing: Int

    init(defaultScope: ChangesScope, failing: Int) {
        self.defaultScope = defaultScope
        self.failing = failing
    }

    func release() { held?.resume(); held = nil }

    var engine: ChangesEngine {
        var engine = ChangesEngine.fixed([])
        engine.list = { [self] scope, _ in
            lists += 1
            return ChangesList(scope: scope, revision: ChangesRevision(old: "aaaa", new: "bbbb"),
                               comparison: ChangesComparison(head: "working", base: "HEAD"), files: [])
        }
        engine.diffs = { _, _ in ([], []) }
        engine.overview = { [self] in
            overviews += 1
            let request = overviews
            if request <= failing { throw ChangesError(ChangesError.unavailable, "no overview yet") }
            // Later requests than the one held answer at once.
            if holds, held == nil { await withCheckedContinuation { held = $0 } }
            return ChangesOverview(repository: "/tmp", branch: "overview \(request)", defaultScope: defaultScope)
        }
        return engine
    }
}
