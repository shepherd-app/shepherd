import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// What the interactions a person notices cost the main thread: a streamed chunk in a long thread and in a Project's
/// conversation (alone, and as its page draws it), switching threads (a flip, a first show and a switch in a workspace of long
/// threads), typing while a reply streams, ⌘F over a long thread, and a window over 300 agents (its first layout, a status
/// report, ⌘K). Threads are hosted as the workspace hosts them (`deckHosting`). Printed as
/// `PERF | … | … | …` with the body counts each one ran; the budgets that hold on any machine are counts in
/// `ListPerformanceTests`.
///
///     SHEPHERD_PERF_REPORT=1 scripts/check.py ShepherdAppIntegrationTests InteractionCostReport
@Suite("Interaction cost report", .mainActorExclusive,
       .enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_PERF_REPORT"] != nil))
@MainActor
struct InteractionCostReport {
    private let report = PerfReport()

    /// Main-thread CPU for each of `count` runs of `step`, settling the window after each, and what they counted together.
    private func measure(_ window: OffscreenWindow, _ count: Int, _ step: (Int) async throws -> Void) async rethrows -> (median: Double, worst: Double, counts: [String: Int]) {
        var costs: [Double] = []
        SHRenderProbe.start()
        for index in 0..<count {
            let start = ListPerf.threadCPU()
            try await step(index)
            ListPerf.settle(window)
            costs.append(ListPerf.threadCPU() - start)
        }
        let counts = SHRenderProbe.stop()
        return (MainThreadCPU.median(costs), costs.max() ?? 0, counts)
    }

    private func add(_ list: String, _ metric: String, _ result: (median: Double, worst: Double, counts: [String: Int])) {
        report.add(list, "\(metric): main-thread CPU median · worst", String(format: "%.2f ms · %.2f ms", result.median, result.worst))
        report.add(list, "\(metric): bodies", counts: result.counts)
    }

    private static func streamed(_ snapshot: NativeThreadSnapshot, _ index: Int) -> NativeThreadSnapshot {
        var next = snapshot
        next.revision += UInt64(index + 1)
        next.running = true
        next.provisional = [ThreadFixture.streaming("Streaming" + String(repeating: " more words", count: (index + 1) * 4))]
        return next
    }

    @Test func aLongThread() async throws {
        let label = "thread (300 turns)"
        let thread = FakeThread(ThreadFixture.snapshot(ThreadFixture.history(600)), header: true, deckHosting: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await Task.sleep(for: RenderCostReport.atRest)
        let base = thread.snapshot
        add(label, "streamed chunk", try await measure(thread.window, 20) { await thread.serve(Self.streamed(base, $0)) })
        var finished = base
        finished.revision += 100
        await thread.serve(finished)
        ListPerf.settle(thread.window)
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(thread.window)
        // The flip and the layout it causes, as switching agents does; the pull a shown thread makes lands after.
        add(label, "switch away and back", try await measure(thread.window, 10) { index in
            thread.visibility.active = !index.isMultiple(of: 2)
            thread.visibility.motionPaused = index.isMultiple(of: 2)
        })
    }

    @Test func typingWhileAReplyStreams() async throws {
        let label = "composer (40 turns, streaming)"
        let thread = ComposerThread(messages: 80, focused: true, animated: false, running: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await thread.settle()
        add(label, "keystroke", try await measure(thread.window, 20) { _ in thread.type("x") })
    }

    /// A Project's conversation on its coordinator's thread: 120 turns, 40 tasks, a typed task receipt in every third reply.
    @Test func aProjectConversation() async throws {
        let label = "project conversation (120 turns, 40 tasks)"
        let fixture = try await ProjectConversationFixture()
        defer { fixture.close() }
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(fixture.window)
        add(label, "streamed chunk", try await measure(fixture.window, 20) { await fixture.stream($0) })
    }

    @Test func findInALongThread() async throws {
        let label = "find (300 turns)"
        let thread = FakeThread(ThreadFixture.snapshot(ThreadFixture.history(600)), focused: true, deckHosting: true)
        defer { thread.close() }
        try await thread.waitUntilReady()
        try await Task.sleep(for: RenderCostReport.atRest)
        add(label, "open ⌘F", try await measure(thread.window, 1) { _ in thread.commands.send(.find, to: "fake") })
        try await eventuallyOnMain("the find field to take the keyboard") {
            ListPerf.settle(thread.window)
            return ThreadFindTests.focusedField(in: thread.window) == "Find in thread"
        }
        let editor = try #require(thread.window.window.firstResponder as? NSTextView)
        add(label, "keystroke", try await measure(thread.window, 6) { index in
            editor.insertText(String("Answer"[String.Index(utf16Offset: index, in: "Answer")]),
                              replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        })
    }

    /// The window over a fleet of 300 agents in 40 spaces: its first layout, a status report, and ⌘K.
    @Test func aFleet() async throws {
        let label = "window (300 agents, 40 spaces)"
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start(with: ListFixtures.fleet(in: app.dir))
        SHRenderProbe.start()
        let start = ListPerf.threadCPU()
        let window = OffscreenWindow(size: CGSize(width: 1400, height: 900), dark: true, RootView(vm: vm))
        ListPerf.settle(window)
        let first = ListPerf.threadCPU() - start
        add(label, "first layout", (first, first, SHRenderProbe.stop()))
        defer { window.close() }
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(window)
        add(label, "status report", try await measure(window, 20) { index in
            var next = vm.state
            let agent = index * 7 % next.agents.count
            next.agents[agent].status = next.agents[agent].status == .working ? .done : .working
            vm.adopt(next)
        })
        add(label, "open ⌘K", try await measure(window, 1) { _ in vm.showCommandPalette = true })
        add(label, "status report under ⌘K", try await measure(window, 10) { index in
            var next = vm.state
            let agent = index * 11 % next.agents.count
            next.agents[agent].status = next.agents[agent].status == .working ? .done : .working
            vm.adopt(next)
        })
    }

    /// The same conversation as the app draws it: the Project page over the window's column (`RootView`), before its first message.
    @Test func aProjectPage() async throws {
        let label = "project page (120 turns)"
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        app.settings.projectsEnabled = true
        let vm = try await app.start()
        guard case .project(let project) = try await app.server.logicalProjects(
            .create(projectID: ProjectID(), name: "Sample App", goal: "Build a shared reading list", linkedSpaceIDs: [])) else {
            Issue.record("no project"); return
        }
        try await eventuallyOnMain("the project arrives") { vm.state.projects.count == 1 }
        let ref = LogicalProjectRef(home: .local, id: project.id)
        vm.openLogicalProject(ref)
        let base = ThreadFixture.snapshot(ThreadFixture.history(240))
        var snapshot = base
        let store = vm.emptyProjectConversation
        let window = OffscreenWindow(size: CGSize(width: 1600, height: 900), dark: true, RootView(vm: vm))
        defer { window.close() }
        Task { await store.run(request: { value in
            if case .snapshot = value { return .snapshot(value: snapshot) }
            return .failure(code: "x", message: "unscripted")
        }) }
        try await eventuallyOnMain("the conversation to load") { ListPerf.settle(window); return store.rows.count >= 240 }
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(window)
        add(label, "streamed chunk", try await measure(window, 20) { index in
            var next = base
            next.revision += UInt64(index + 1)
            next.running = true
            next.provisional = [ThreadFixture.streaming("Streaming" + String(repeating: " more words", count: (index + 1) * 4))]
            snapshot = next
            await store.refresh()
        })
        // The page's own thread polls too (an empty Project's fixed snapshot): measured only if this fixture's snapshot held throughout.
        #expect(store.rows.count >= 240, "the thread kept the fixture's turns")
    }

    /// Four agents on stub pis, each with 150 rich turns (prose, a tool call and its result, a code block): showing each for the first
    /// time after a launch, then switching between two already shown.
    @Test func aWorkspaceOfLongThreads() async throws {
        let label = "workspace (4 agents × 150 rich turns)"
        let app = try AppHarness()
        defer { app.stop() }
        let (vm, window, agents) = try await MountedWorkspace.open(4, in: app, size: CGSize(width: 1400, height: 900),
                                                                    env: { _ in ["STUB_PI_STRESS": "150,0,0,0"] }, mounting: .launch)
        defer { window.close() }
        for agent in agents { _ = try await app.readyThread(agent.agent.id) }
        try await Task.sleep(for: RenderCostReport.atRest)
        ListPerf.settle(window)
        func shown(_ agent: AgentFixture) async throws {
            try await MountedWorkspace.show(agent, in: vm, window: window)
            let store = vm.threadStores.store(for: agent.agent.id)
            try await eventuallyOnMain("\(agent.agent.name)'s thread to draw its turns") {
                ListPerf.settle(window)
                return store.ready && store.rows.count >= 10
            }
        }
        add(label, "first show", try await measure(window, 3) { index in try await shown(agents[index + 1]) })
        add(label, "switch between two shown", try await measure(window, 10) { index in try await shown(agents[index % 2]) })
    }
}
