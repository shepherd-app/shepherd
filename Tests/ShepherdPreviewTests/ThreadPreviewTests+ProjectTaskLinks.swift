import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// A Project coordinator's replies that name its tasks: the activity line, the card of each task it started, and the prose that links
/// tasks (`shepherd-project-task://`) as chips. The Project, its tasks and their phases are a fixture; the transcript is drawn by the
/// real thread with the Project conversation's environment (`ConversationThread`), and every card and chip resolves against the
/// Project's presentation as the app resolves it.
extension ThreadPreviewTests {
    private static func projectTaskFixture() -> (ShepherdCore.Project, NativeThreadSnapshot) {
        var project = ShepherdCore.Project(name: "acme-web")
        func task(_ title: String, _ phase: ProjectTask.Phase, question: String? = nil) -> ProjectTask {
            var task = ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: title, prompt: "p", phase: phase)
            task.question = question
            return task
        }
        let filters = task("Add saved filters to the reading list page", .running)
        let api = task("Library API draft", .waiting, question: "Who should organize a new shared reading list?")
        let widget = task("Reading widget mockup", .resolved)
        let research = task("Research how small teams organize shared reading lists, bookmarks and tags across tools", .running)
        let copy = task("Checkout copy review", .running), audit = task("Accessibility pass", .settled)
        project.tasks = [filters, api, widget, research, copy, audit]
        func url(_ task: ProjectTask) -> String { ProjectTaskLinks.url(project: project.id, task: task.id) }
        func assign(_ id: String, _ task: ProjectTask, at: Double) -> NativeThreadMessage {
            NativeThreadMessage(entryID: "t-\(id)", role: "toolResult", blocks: [NativeThreadBlock(kind: .text, text: "Assigned.")],
                                toolName: "project_assign", toolCallID: id, argumentsText: #"{"title":"\#(task.title)"}"#, status: "complete",
                                timestamp: at + 400, startedAt: at,
                                projectAction: NativeProjectAction(projectID: project.id, revision: 1, operationID: UUID(), taskID: task.id))
        }
        let start = Date().timeIntervalSince1970 * 1000 - 600_000
        var snapshot = Threads.empty
        snapshot.messages = [
            ActivityThreads.user("u0", "Can you add saved filters to the reading list?", at: start),
            ActivityThreads.tool("r1", "read", ["path": "src/pages/reading-list.tsx"], output: "…", start: start + 1_000, end: start + 1_300),
            ActivityThreads.tool("r2", "read", ["path": "src/components/filter-bar.tsx"], output: "…", start: start + 1_400, end: start + 1_700),
            assign("a1", filters, at: start + 2_000),
            ActivityThreads.assistant("m1", "I started [Add saved filters to the reading list page](\(url(filters))) from `main`. It adds a filter bar "
                      + "and remembers the last filter; I'll tell you when it has a PR.", at: start + 3_000),
            ActivityThreads.user("u1", "And the reading list work?", at: start + 60_000),
            assign("a2", widget, at: start + 61_000),
            assign("a3", research, at: start + 61_500),
            assign("a4", api, at: start + 61_700),
            ActivityThreads.assistant("m2", """
                The [Reading widget mockup](\(url(widget))) is resolved and the [Library API draft](\(url(api))) waits on you: it asks who \
                organizes a new shared list. [Research how small teams organize shared reading lists](\(url(research))) is still \
                running, and [an old task](shepherd-project-task://\(project.id.rawValue)/gone) is gone, so its link is only words.
                """, at: start + 62_000),
            ActivityThreads.user("u2", "Start the checkout work too.", at: start + 120_000),
            assign("a5", copy, at: start + 121_000),
            assign("a6", audit, at: start + 121_500),
            ActivityThreads.assistant("m3", "Both are started; I'll report back when either needs you.", at: start + 122_000),
        ]
        return (project, snapshot)
    }

    private func renderProjectTasks(_ surface: String, size: CGSize) async throws {
        let (project, snapshot) = Self.projectTaskFixture()
        let fixture = ThreadFixture(snapshot)
        defer { fixture.store.stop() }
        let store = fixture.store
        let presentation = ProjectPagePresentation(project)
        // The fixture's turns, as the store rows them: each person's message starts one.
        let turns = snapshot.messages.reduce(into: [[NativeThreadMessage]]()) { turns, message in
            if message.role == "user" || turns.isEmpty { turns.append([]) }
            turns[turns.count - 1].append(message)
        }
        let resolver = ProjectActionResolver(project: project, presentation: presentation,
                                             firstReferences: ProjectActionResolver.firstTaskReferences(snapshot.messages),
                                             namedInReply: ProjectActionResolver.namedInReply(turns, project: project.id))
        // The card as `ProjectTaskCard` draws it, without the view model it reads a worker's live activity from.
        let cards = ProjectActionCards(resolved: { resolver.resolve($0) }, card: { card in
            guard case .task(let row) = card else { return AnyView(EmptyView()) }
            let waiting = row.group == .waiting
            return AnyView(SHLeadTaskCard(title: row.title, tone: row.tone, detail: waiting ? nil : row.outcomeLine,
                                          question: waiting ? row.detail : nil, files: [], open: {}, viewThread: waiting ? {} : nil))
        })
        try await Preview.render(surface, size: size, ready: { store.ready && !store.rows.isEmpty }) {
            fixture.thread(title: "acme-web", workingDirectory: "~/Developer/acme-web")
                .environment(\.shUserBubbleMetrics, .lead)
                .environment(\.shProseHalfLeading, true)
                .environment(\.projectActionCards, cards)
                .environment(\.shProseTaskLinks, ProjectTaskLinks.table(project: project.id, presentation: presentation))
        }
    }

    /// The coordinator's replies at a wide window: a task started and named is its chip alone; three named together (and one gone)
    /// keep only the card of the one that waits on you; two started without being named are their cards.
    @Test func projectTaskReferences() async throws {
        try await renderProjectTasks("project-task-references", size: CGSize(width: 1180, height: 900))
    }

    /// The same at a narrow window, where chips wrap with the sentence.
    @Test func projectTaskReferencesNarrow() async throws {
        try await renderProjectTasks("project-task-references-narrow", size: CGSize(width: 620, height: 1080))
    }
}
