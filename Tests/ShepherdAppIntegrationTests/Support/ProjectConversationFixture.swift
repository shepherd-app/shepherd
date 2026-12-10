import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
@testable import ShepherdApp

/// A Project's conversation (`ConversationThread`) in an off-screen window, over its coordinator's thread: `turns` turns, 40 tasks,
/// and a typed task receipt in every third reply. Its pi is an in-process closure serving `snapshot`; `stream` serves a growing reply.
@MainActor
final class ProjectConversationFixture {
    let app: AppHarness
    let vm: ShepherdViewModel
    let store: NativeThreadStore
    let window: OffscreenWindow
    private(set) var snapshot: NativeThreadSnapshot
    private let base: NativeThreadSnapshot
    private var revision: UInt64 = 0

    init(turns: Int = 120) async throws {
        app = try AppHarness()
        vm = try await app.start()
        let agent = AgentID()
        var project = Project(name: "Sample App", coordinatorAgentID: agent)
        let space = SpaceID()
        project.tasks = (0..<40).map { index in
            ProjectTask(operationID: UUID(), spaceID: space, title: "Task \(index)", prompt: "Do \(index)",
                        phase: [.running, .waiting, .settled, .resolved][index % 4])
        }
        var messages: [NativeThreadMessage] = []
        for index in 0..<turns {
            messages.append(ThreadFixture.user("u\(index)", "Question \(index)"))
            if index % 3 == 0 {
                let task = project.tasks[index / 3 % project.tasks.count]
                messages.append(NativeThreadMessage(entryID: "r\(index)", role: "toolResult", blocks: [], toolName: "project_assign",
                                                    toolCallID: "c\(index)", status: "done", truncated: false,
                                                    projectAction: NativeProjectAction(projectID: project.id, revision: 1,
                                                                                       operationID: task.operationID, taskID: task.id)))
            }
            messages.append(ThreadFixture.assistant("a\(index)", "Answer \(index). " + ThreadFixture.answer))
        }
        base = ThreadFixture.snapshot(messages)
        snapshot = base
        store = vm.threadStores.store(for: agent)
        let ref = LogicalProjectRef(home: .local, id: project.id)
        window = OffscreenWindow(size: CGSize(width: 1300, height: 900), dark: true,
                                 ConversationThread(vm: vm, ref: ref, project: project, presentation: ProjectPagePresentation(project), agent: agent))
        let request: NativeThreadStore.Request = { [weak self] value in
            guard let self else { return .failure(code: "gone", message: "harness released") }
            if case .snapshot = value { return .snapshot(value: self.snapshot) }
            return .failure(code: "x", message: "unscripted")
        }
        // The page's own thread polls through the host; this stands in for it, as the conversation tests run the coordinator's store.
        Task { [store] in await store.run(request: request) }
        try await eventuallyOnMain("the conversation to load") {
            ListPerf.settle(window)
            return store.ready && store.rows.count >= turns
        }
    }

    /// Serves the reply streaming, `index` chunks in, and has the store pull it.
    func stream(_ index: Int) async {
        var next = base
        revision += 1
        next.revision = base.revision + revision
        next.running = true
        // Paragraphs, as a reply streams: the last one grows.
        let words = (index + 1) * 6
        let text = (0..<words / 40).map { _ in "A finished paragraph" + String(repeating: " of words", count: 18) }.joined(separator: "\n\n")
            + "\n\nStreaming" + String(repeating: " more words", count: words % 40)
        next.provisional = [ThreadFixture.streaming(text)]
        snapshot = next
        await store.refresh()
    }

    func close() {
        store.stop()
        window.close()
        app.stop()
    }
}
