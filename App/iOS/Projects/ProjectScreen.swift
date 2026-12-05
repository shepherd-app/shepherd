import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Project's page: the ongoing conversation with its coordinator. Wide enough (iPad, an open
/// iPhone Duo) the task list stands beside it; otherwise Tasks is pushed from the strip over the
/// composer or the toolbar.
struct ProjectScreen: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let project = projects.model.project(ref)
        Group {
            if let project {
                if sizeClass == .regular {
                    PadListDetail(listWidth: MobileLayout.projectTasksWidth) {
                        ProjectTaskList(ref: ref)
                    } detail: {
                        ProjectConversation(ref: ref, project: project, showsSummary: false)
                    } single: {
                        ProjectConversation(ref: ref, project: project, showsSummary: true)
                    }
                } else {
                    ProjectConversation(ref: ref, project: project, showsSummary: true)
                }
            } else {
                SHEmptyState(Text("This project is gone"), message: "It was deleted on its host, or its host was forgotten.") {}
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.sh.bgWindow)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(project?.name ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let project {
                let needsYou = projects.pages[ref]?.needsYou ?? 0
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if sizeClass != .regular {
                        Button { navigator.open(.projects(.tasks(ref))) } label: {
                            Label(needsYou > 0 ? "Tasks, \(needsYou) need you" : "Tasks", systemImage: "list.bullet")
                        }
                        .badge(needsYou)
                    }
                }
                ToolbarOverflowMenu {
                    Button("New thread", systemImage: "plus") { navigator.present(.projects(.assign(ref))) }
                        .disabled(!projects.canRun(ref) || project.linkedSpaces.isEmpty)
                    if projects.host(ref)?.supports(RemoteProtocol.logicalProjectFilesCapability) == true {
                        Button("Files", systemImage: "doc") { navigator.open(.projects(.files(ref, path: ""))) }
                    }
                    // The person's Pause or Resume (ProjectLead-PausedV2), as on the Mac's Project settings.
                    let paused = project.paused && project.pausedByPerson
                    if project.archived {
                        if projects.canArchive(ref) {
                            Button("Unarchive project", systemImage: "tray.and.arrow.up") {
                                Task { _ = await projects.model.setArchived(ref, false) }
                            }
                            .disabled(!projects.canEdit(ref))
                        }
                    } else {
                        Button(paused ? "Resume project" : "Pause project", systemImage: paused ? "play" : "pause") {
                            Task { _ = await projects.model.setPaused(ref, !paused) }
                        }
                        .disabled(!projects.canEdit(ref) || (paused && project.interruptPending))
                    }
                    Button("Project settings", systemImage: "gearshape") { navigator.open(.projects(.settings(ref))) }
                }
            }
        }
    }
}

/// The coordinator's own native thread, read through the owner (`ProjectRuntimeTransport.conversation`),
/// never a copied transcript. Before the first message there is no coordinator: the overview
/// stands in and the first send creates the conversation.
private struct ProjectConversation: View {
    let ref: LogicalProjectRef
    let project: Project
    let showsSummary: Bool
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false

    private struct RunKey: Equatable {
        var session: UUID?
        var owner: UUID
        var coordinator: AgentID?
        var active: Bool
    }

    var body: some View {
        let thread = projects.thread(ref)
        let store = thread.store
        let host = projects.host(ref)
        let page = projects.pages[ref]
        let key = RunKey(session: host?.session, owner: project.ownerID, coordinator: project.coordinatorAgentID, active: visible && scenePhase == .active)
        let offline = project.paused || host?.connectedClient == nil
        Group {
            if project.coordinatorAgentID == nil {
                ScrollView { ProjectOverview(ref: ref, project: project, store: store).padding(MobileLayout.gutter) }
            } else if let synthetic = AgentRef.project(ref, task: nil) {
                ThreadTranscript(ref: synthetic, store: store, banner: banner(host: host, store: store))
                    .environment(\.projectTranscript, true)
                    .environment(\.projectWakeups, ProjectWakeups.operations(project))
                    // A design the Project made, named on a line of its own in the coordinator's reply, draws its card there; a design
                    // named mid-sentence is a chip that opens it. Other task references stay words here.
                    .environment(\.shProseTaskLinks, ProjectDesignLinks.table(ref, rows: page?.rows ?? []))
                    .environment(\.shProseTaskCard, { [ref, page] url in
                        guard let row = ProjectDesignLinks.row(url, ref: ref, rows: page?.rows ?? []) else { return AnyView(EmptyView()) }
                        return AnyView(ProjectDesignTaskCard(ref: ref, row: row))
                    })
                    .environment(\.openURL, OpenURLAction { [ref, page, projects, navigator] url in
                        guard url.scheme == SHProseTaskLinks.scheme else { return .systemAction }
                        if let row = ProjectDesignLinks.row(url.absoluteString, ref: ref, rows: page?.rows ?? []) {
                            projects.open(ref, row: row, navigator: navigator)
                        }
                        return .handled
                    })
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: MobileLayout.composerSpacing) {
                if project.archived { ProjectArchivedNotice(ref: ref) }
                ProjectDock(ref: ref, project: project, page: page, showsSummary: showsSummary)
                if let synthetic = AgentRef.project(ref, task: nil) {
                    ThreadComposer(ref: synthetic, project: projects.composer(ref))
                }
            }
            .background(Color.sh.bgWindow)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: offline, initial: true) { _, offline in
            if project.coordinatorAgentID != nil { store.offline = offline }
        }
        .task(id: key) {
            guard key.active, key.coordinator != nil, let session = key.session else {
                thread.viewers.rest(detached: key.session == nil)
                return
            }
            await thread.viewers.run(connection: session) { [projects] in try await projects.native(ref, request: $0) }
        }
    }

    private func banner(host: MobileHost?, store: NativeThreadStore) -> String? {
        guard let host else { return "This host was forgotten." }
        if !host.phase.isConnected { return "\(host.name) is offline · showing the last known conversation" }
        // An archived Project's notice, with Unarchive, is drawn over the composer (`ProjectArchivedNotice`).
        if project.archived { return nil }
        if project.paused && project.pausedByPerson {
            return project.interruptPending ? "Paused. Stopping threads at a safe point. Messages wait until you resume."
                : "Paused. Threads stopped at a safe point and nothing new starts. Messages wait until you resume."
        }
        if project.paused { return "Shepherd stopped this project. Your next message starts it again." }
        return store.loadError
    }
}

/// "Archived. Nothing runs and it's out of your project list. Its conversation, memory and threads are kept." and Unarchive, over the
/// composer in the paused line's place (ProjectArchiveB). Unarchive resumes the project.
private struct ProjectArchivedNotice: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        HStack(spacing: SH.Space.m) {
            Text("Archived. Nothing runs and it's out of your project list. Its conversation, memory and threads are kept.")
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if projects.canArchive(ref) {
                Button("Unarchive") { Task { _ = await projects.model.setArchived(ref, false) } }
                    .buttonStyle(.sh(.secondary))
                    .disabled(!projects.canEdit(ref))
            }
        }
        .padding(SH.Space.m)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        .padding(.horizontal, sizeClass == .regular ? MobileLayout.padThreadGutter : MobileLayout.gutter)
        .accessibilityElement(children: .contain)
    }
}

/// What sits over the composer, in the Mac's order: Space offers, workers' questions, the count strip.
private struct ProjectDock: View {
    let ref: LogicalProjectRef
    let project: Project
    let page: ProjectPagePresentation?
    let showsSummary: Bool
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let offers = project.spaceProposals.filter { $0.phase == .pending }
        let questions = (page?.rows ?? []).filter { $0.phase == .waiting && !$0.answerHeld }
        VStack(spacing: MobileLayout.composerSpacing) {
            ForEach(offers) { ProjectSpaceOffer(ref: ref, proposal: $0) }
            if projects.thread(ref).store.dialogs.isEmpty {
                ForEach(questions) { ProjectTaskQuestion(ref: ref, task: $0, runsWorker: true) }
            }
            if showsSummary, let summary = page?.summary {
                Button { navigator.open(.projects(.tasks(ref))) } label: {
                    HStack(spacing: SH.Space.s) {
                        Text(summary).font(.sh(.caption))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .foregroundStyle(Color.sh.textTertiary)
                    .frame(minHeight: SH.Height.touch)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show project tasks")
                .accessibilityValue(summary)
            }
        }
        .padding(.horizontal, sizeClass == .regular ? MobileLayout.padThreadGutter : MobileLayout.gutter)
    }
}

/// The empty conversation (ProjectLead-EmptyV2): the name and goal, where its context lives, and
/// Suggestions that put words in the composer for the person to read and send.
private struct ProjectOverview: View {
    let ref: LogicalProjectRef
    let project: Project
    let store: NativeThreadStore
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let spaces = projects.host(ref)?.state.spaces ?? []
        let names = project.linkedSpaces.compactMap { link in spaces.first { $0.id == link.spaceID }?.name }
        VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text(project.name).font(.sh(.title, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if !project.goal.isEmpty {
                    Text(project.goal).font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SettingsCard {
                Button { navigator.open(.projects(.settings(ref))) } label: {
                    SettingsRow("Spaces", subtitle: names.isEmpty ? "None yet · add in settings" : names.joined(separator: ", "),
                              subtitleMono: false, leading: .symbol("folder"))
                }
                .buttonStyle(.shRow(radius: 0))
                Button { navigator.open(.projects(.settings(ref))) } label: {
                    SettingsRow("Instructions, memory", subtitle: "In project settings", subtitleMono: false, leading: .symbol(SHGlyph.document.symbolName))
                }
                .buttonStyle(.shRow(radius: 0))
            }
            VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                SettingsCaption("Suggestions")
                SettingsCard {
                    ForEach(Self.suggestions(firstSpace: names.first), id: \.self) { text in
                        Button { store.draft = text } label: {
                            SettingsRow(text, leading: .symbol("sparkles"), chevron: false)
                        }
                        .buttonStyle(.shRow(radius: 0))
                    }
                }
            }
        }
        .frame(maxWidth: MobileLayout.threadMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    static func suggestions(firstSpace: String?) -> [String] {
        var items = ["Set up this project from my recent threads", "Help me work out a plan for this project"]
        if let firstSpace { items.append("Look around \(firstSpace) and suggest first threads") }
        return items
    }
}
