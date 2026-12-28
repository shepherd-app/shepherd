import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import ShepherdViews
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// What dispatched threads sent back, in the lead's thread (WorkReturnMac, WorkReturnStates). The deliveries are the ones the host
/// makes (`OrchestratorLead`, `OrchestratorText.updates`).
@Suite("Work report previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR to render previews"))
@MainActor
struct WorkReportPreviewTests {
    struct Work {
        var title: String
        var end: (inout OrchestratorLead, AgentID) -> Void
        var open = true
    }

    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let folding = """
        The fold rebuilds the navigator before the saved split is read, so the side pane always opens at its default width. Unfolding \
        within a second hides it, because the old view is still there.

        The smallest fix is to read the width when the pane mounts, in `SidePaneLayout.swift`. Three ways to do it:

        - Read it in the pane's own `onAppear`
        - Keep the navigator across the fold
        - Save the width per display
        """

    static func finished(_ title: String, _ text: String, pull: Int? = nil, open: Bool = true) -> Work {
        Work(title: title, end: { lead, thread in
            lead.turnEnded(thread, text: text, pullRequest: pull.map { .init(number: $0, url: "https://example.org/pull/\($0)", merged: false) }, at: now)
        }, open: open)
    }

    static let scrollback = finished("Keep terminal scrollback after a host update",
                                     "Terminals keep their scrollback when the host updates in place.\n\nThe host writes each terminal's last 4 MB beside its state before it stops, and reads it back on start.", pull: 1448)
    static let split = finished("Find why Duo loses its split after folding", folding)
    static let uploads = Work(title: "Retry uploads that drop on cellular") { lead, thread in
        lead.turnFailed(thread, "The provider was overloaded and the turn stopped after 5 tries.", at: now)
    }
    static let asks = Work(title: "Choose how long to keep build logs") { lead, thread in
        lead.needsPerson(thread, "Keep build logs for 30 or 90 days?", tellLead: true, at: now)
    }
    static let stuck = Work(title: "Speed up the search index") { lead, thread in lead.quiet(thread, minutes: 20, at: now) }
    static let long = finished("Audit every settings write", "# Settings writes\n\n" + (1...90).map {
        "\($0). `SettingsStore` writes key \($0) once, on the main actor, and reads it back after a relaunch."
    }.joined(separator: "\n"))
    static let closed = finished("Remove the old picker", "Removed the picker and its two callers.", open: false)

    /// The lead's thread, with the deliveries between the person's words and the lead's.
    @MainActor final class Scene {
        var messages: [NativeThreadMessage] = []
        var links: [SHThreadLink] = []
        private var at = WorkReportPreviewTests.now.timeIntervalSince1970 * 1000

        func user(_ text: String) { add("user", text) }
        func agent(_ text: String) { add("assistant", text) }

        func delivery(_ works: [Work], from first: Int = 12, marked: Bool = true) throws {
            var lead = OrchestratorLead()
            // Numbers a lead that has been at it for a while gives.
            for _ in 1..<first { _ = try lead.add(.init(title: "earlier", brief: "b", spaceID: SpaceID()), at: now) }
            for work in works {
                let thread = AgentID(), id = try lead.add(.init(title: work.title, brief: "b", spaceID: SpaceID()), at: now)
                let claimed = lead.claim(id, thread: thread, branch: nil, at: now)
                #expect(claimed)
                work.end(&lead, thread)
                if work.open { links.append(SHThreadLink(id: thread.rawValue.lowercased(), title: work.title, state: .done, location: "This Mac", project: "Shepherd")) }
            }
            let (text, batch) = OrchestratorText.updates(lead.updates, in: lead)
            add("user", text)
            if marked { messages[messages.count - 1].workReportBatch = batch }
        }

        private func add(_ role: String, _ text: String) {
            at += 60_000
            messages.append(NativeThreadMessage(entryID: "m\(messages.count)", role: role, blocks: [.init(kind: .text, text: text)], timestamp: at))
        }

        var reports: [NativeWorkReport] { messages.flatMap(\.workReports) }
    }

    private func render(_ name: String, _ scene: Scene, open: [Int] = [], full: [Int] = [], size: CGSize = CGSize(width: 1000, height: 820)) async throws {
        var snapshot = Threads.empty
        snapshot.messages = scene.messages
        let fixture = ThreadFixture(snapshot)
        defer { fixture.store.stop() }
        let reports = scene.reports
        for index in open { fixture.store.workReports.toggle(reports[index].id) }
        for index in full { fixture.store.workReports.showFull(reports[index].id) }
        let links = SHThreadLinks(scene.links) { _ in }
        try await Preview.renderMatrix(name, size: size, ready: { fixture.store.ready && !fixture.store.rows.isEmpty }) {
            fixture.thread(title: "Shepherd fixes")
                .environment(\.shThreadLinks, links)
                .environment(\.workReportPullRequests, WorkReportPullRequests(key: "preview") { _, _ in {} })
        }
    }

    private static func batch() throws -> Scene {
        let scene = Scene()
        scene.user("Fix the lost scrollback, find out why Duo forgets its split, and make uploads survive a bad signal.")
        scene.agent("I sent these to three threads: W12, W13 and W14.")
        try scene.delivery([scrollback, split, uploads])
        scene.agent("W12 is with a reviewer now. W13 found the cause, so I'm sending the fix to a new thread. W14 stopped on a provider error; I told it to go on.")
        scene.user("Good. Don't merge the upload change until I've tried it on the train.")
        return scene
    }

    @Test func aBatchClosed() async throws { try await render("work-reports-batch", Self.batch()) }

    @Test func aBatchWithOneOpen() async throws { try await render("work-reports-open", Self.batch(), open: [1]) }

    /// Every way a turn ends, one delivery each.
    @Test func everyStatusAlone() async throws {
        let scene = Scene()
        for (index, work) in [Self.scrollback, Self.uploads, Self.asks, Self.stuck].enumerated() { try scene.delivery([work], from: 12 + index) }
        try await render("work-reports-states", scene, open: [0])
    }

    /// Longer than a card shows and longer than the host carries; then in full.
    @Test func aLongReport() async throws {
        let scene = Scene()
        try scene.delivery([Self.long, Self.closed])
        try await render("work-reports-long", scene, open: [0, 1])
        try await render("work-reports-full", scene, open: [0], full: [0])
    }

    /// The same words pasted by the person stay their message.
    @Test func aPastedCopy() async throws {
        let scene = Scene()
        try scene.delivery([Self.uploads], marked: false)
        scene.agent("That is a copy of a report. What should I do with it?")
        try await render("work-reports-pasted", scene, size: CGSize(width: 1000, height: 420))
    }

    /// Up next: one steering, one waiting, and the person's own between them. Under the pointer only the person's offers Edit.
    @Test func upNext() async throws {
        let scene = Scene()
        try scene.delivery([Self.split])
        try scene.delivery([Self.scrollback, Self.uploads], from: 13)
        func waiting(_ index: Int, _ state: NativeQueuedMessage.State) -> NativeQueuedMessage {
            var item = NativeQueuedMessage(id: UUID(), text: scene.messages[index].blocks[0].text, sentAt: 0, state: state)
            item.workReportBatch = scene.messages[index].workReportBatch
            return item
        }
        let queue = [waiting(0, .steering), NativeQueuedMessage(id: UUID(), text: "Then update the release notes.", sentAt: 0), waiting(1, .queued)]
        var snapshot = Threads.empty
        snapshot.running = true
        snapshot.messages = [NativeThreadMessage(entryID: "u", role: "user", blocks: [.init(kind: .text, text: "Look at the open pull requests.")],
                                                 timestamp: Self.now.timeIntervalSince1970 * 1000)]
        for (name, hovered) in [("work-reports-queue", nil), ("work-reports-queue-report-hover", 2), ("work-reports-queue-person-hover", 1)] as [(String, Int?)] {
            let fixture = QueueThreadFixture(snapshot, queue: queue)
            if let hovered { fixture.state.hover(queue[hovered].id.uuidString).hovering = true }
            try await Preview.renderMatrix(name, size: CGSize(width: 1000, height: 480), ready: { fixture.state.rows.count == 3 }) {
                fixture.thread(title: "Shepherd fixes")
            }
            fixture.store.stop()
        }
    }

    /// Read while the lead was at work: between its tool calls, not steered in by the person.
    @Test func midTurn() async throws {
        let scene = Scene()
        scene.user("Look at the open pull requests.")
        scene.messages.append(NativeThreadMessage(entryID: "t", role: "toolResult", blocks: [.init(kind: .text, text: "ok")], toolName: "bash",
                                                  toolCallID: "c", argumentsText: #"{"command":"gh pr list"}"#, status: "complete"))
        try scene.delivery([Self.scrollback, Self.uploads])
        scene.messages[scene.messages.count - 1].origin = .steered
        scene.agent("Two are ready. W12 also just came back.")
        try await render("work-reports-mid-turn", scene, size: CGSize(width: 1000, height: 560))
    }
}
