import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote

struct ProjectsDestination: View {
    let route: ProjectsRoute

    var body: some View {
        switch route {
        case .list: ProjectsTabRoot()
        case .project(let ref): ProjectScreen(ref: ref)
        case .tasks(let ref): ProjectTasksScreen(ref: ref)
        case .task(let ref, let task): ProjectTaskScreen(ref: ref, task: task)
        case .files(let ref, let path): ProjectFilesScreen(ref: ref, path: path)
        case .usage(let ref): ProjectUsageScreen(ref: ref)
        case .settings(let ref): ProjectSettingsScreen(ref: ref)
        case .orchestrator(let host): OrchestratorLeadScreen(host: host)
        case .orchestratorWork(let host): OrchestratorWorkScreen(host: host)
        case .orchestratorRecord(let host): OrchestratorEvidenceScreen(host: host)
        case .create(let host): NewProjectScreen(host: host)
        case .assign(let ref): AssignProjectTaskScreen(ref: ref)
        }
    }
}

/// The Projects tab's root, and the iPad's list screen: Orchestrators once a host serves them, else an older host's Projects.
struct ProjectsTabRoot: View {
    @Environment(MobileOrchestrators.self) private var orchestrators

    var body: some View {
        if orchestrators.replacesProjects { OrchestratorsScreen() } else { ProjectsScreen() }
    }
}

extension MobileLayout {
    /// iPad: the task list beside the Project's conversation (the Mac pane's minimum).
    static let projectTasksWidth: CGFloat = 380
    /// The Memory section's instructions editor.
    static let projectInstructionsMinHeight: CGFloat = 160
    /// A name or goal field in a Settings row: as wide as the row allows, at most this.
    static let projectSettingsFieldWidth: CGFloat = 260
    static let projectPromptMinHeight: CGFloat = 120
    /// The most pixels a Files preview decodes an image to: an iPad's full-width List at 2x.
    static let projectFilePreviewPixels = CGSize(width: 2048, height: 2048)
}

/// A thread's turns as the transcript draws them for a Project: a key no ordinary-thread route
/// knows, so nothing a turn offers (review, undo, subagents) reaches an agent through the
/// ordinary transport.
extension AgentRef {
    static func project(_ ref: LogicalProjectRef, task: ProjectTaskID?) -> AgentRef? {
        guard case .host(let host) = ref.home else { return nil }
        return AgentRef(host: host, agent: AgentID(rawValue: "project:\(ref.id.rawValue):\(task?.rawValue ?? "conversation")"))
    }
}

extension EnvironmentValues {
    /// Set around a Project's transcript: its turns offer no ordinary-thread actions.
    @Entry var projectTranscript = false
    /// Set around a Project coordinator's transcript: the owner's own worker-event deliveries (`ProjectWakeups.operations`), which
    /// are the coordinator's input, not the person's words, and are never drawn.
    @Entry var projectWakeups: Set<UUID> = []
}

/// Ages as the Mac's pane says them: "29m", "2h", "3d".
enum ProjectAge {
    static func text(_ milliseconds: Double, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince1970 - milliseconds / 1000)
        if seconds < 3600 { return "\(max(1, Int(seconds / 60)))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86_400))d"
    }
}

extension ProjectTaskRow {
    /// The row's leading dot, by what the task needs.
    var mobileState: AgentState {
        switch group {
        case .waiting: .attention
        case .working: .running
        case .stopped: .idle
        case .resolved: .done
        }
    }

    var line: String? { [lead, detail].compactMap { $0 }.joined(separator: " · ").nilIfEmpty }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension MobileRoute {
    /// Any Projects screen.
    var isProjects: Bool {
        if case .projects = self { return true }
        return false
    }

    /// The Project whose page this is, for its sidebar row.
    var projectRef: LogicalProjectRef? {
        if case .projects(.project(let ref)) = self { return ref }
        return nil
    }
}

extension MobileProjects {
    /// Where an item waiting on you opens: a Project's worker opens its task, a coordinator its
    /// Project, through the owner; any other agent its ordinary thread.
    func route(_ item: FleetAttention) -> MobileRoute {
        let thread = item.ref.agentRef
        let home = LogicalProjectHome.host(thread.host)
        guard let agent = hosts.host(thread.host)?.state.agents.first(where: { $0.id == thread.agent }) else { return item.route }
        if let id = agent.coordinatorFor { return .projects(.project(LogicalProjectRef(home: home, id: id))) }
        if let id = agent.projectWorkerFor {
            let ref = LogicalProjectRef(home: home, id: id)
            if let task = model.project(ref)?.tasks.first(where: { $0.workerAgentID == thread.agent }) {
                return .projects(.task(ref, task.id))
            }
            return .projects(.project(ref))
        }
        return item.route
    }
}
