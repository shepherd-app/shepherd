import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// A design the Project made (Projects · Designs "iPhone · A project design in the conversation"): its card in the conversation, its
// row in the task list, and the "Part of" note over its chat. Everything is the owner's: the design lives on the Project's host.

extension MobileProjects {
    /// A design task's press: its design while the owner serves designs, else its thread.
    func open(_ ref: LogicalProjectRef, row: ProjectTaskRow, navigator: MobileNavigator) {
        if case .host(let host) = ref.home, let design = row.drawnDesignID,
           self.host(ref)?.supports(RemoteProtocol.designsCapability) == true,
           self.host(ref)?.state.designs.contains(where: { $0.id == design }) == true {
            if navigator.layout == .pad {
                // Its breadcrumb goes back to the Project, so the Project is under it.
                navigator.padPath = [.projects(.project(ref)), .padDesign(.design(PadDesignRef(host: host, design: design)))]
                if navigator.padSidebarOverlays { navigator.padColumns = .detailOnly }
            } else {
                DesignsHooks.open(HostDesignRef(host: host, design: design), navigator: navigator)
            }
        } else {
            navigator.open(.projects(.task(ref, row.id)))
        }
    }

    /// A Project design's brief in its chat (found by the chat's agent): which messages the Project sent, under "From <project>".
    func designBrief(host: UUID, agent: AgentID) -> SHProjectBrief? {
        guard let state = hosts.host(host)?.state,
              let design = state.designs.first(where: { $0.agentID == agent }) ?? state.agents.first(where: { $0.id == agent })?.designID
                  .flatMap({ id in state.designs.first { $0.id == id } }),
              let project = design.projectID, let record = model.project(LogicalProjectRef(home: .host(host), id: project)),
              let task = record.tasks.first(where: { $0.drawnDesignID == design.id }) else { return nil }
        return SHProjectBrief(from: "From \(record.name)", operations: Set([task.operationID] + [task.nativeDeliveryID].compactMap { $0 }
            + [design.systemNamespace.map { ProjectDesignNaming.restyleOperation(design.id, system: $0) }].compactMap { $0 }))
    }

    /// "Design · 3 boards · done", "Design · drawing", "Design · needs you".
    func designDetail(_ ref: LogicalProjectRef, row: ProjectTaskRow) -> String {
        let record = row.drawnDesignID.flatMap { id in host(ref)?.state.designs.first { $0.id == id } }
        var parts = ["Design"]
        switch row.group {
        case .working: parts.append(row.phase == .queued || row.phase == .reserved ? "starting" : "drawing")
        case .waiting: parts.append("needs you")
        case .stopped, .resolved:
            // Its chat answering a canvas comment after the task settled: live, though the Project isn't waiting on it.
            if host(ref)?.state.agents.first(where: { $0.id == row.workerAgentID })?.status == .working {
                parts.append("drawing")
            } else {
                if let boards = record?.boardCount, boards > 0 { parts.append(nativeCount(boards, "board")) }
                parts.append("done")
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// The card: the design's first board as drawn on this device, its name and what it is doing; pressing it opens the design.
struct ProjectDesignTaskCard: View {
    let ref: LogicalProjectRef
    let row: ProjectTaskRow
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if case .host(let host) = ref.home, let design = row.drawnDesignID {
            let designs = PadDesigns.of(hosts)
            let pad = PadDesignRef(host: host, design: design)
            let library = designs.library(host)
            let summary = library.listing?.designs.first { $0.id == design }
            let record = projects.host(ref)?.state.designs.first { $0.id == design }
            let thumbnails = PadDesignThumbnails.shared
            SHLeadDesignCard(title: record?.name ?? row.title, detail: projects.designDetail(ref, row: row),
                             hasPreview: thumbnails.image(pad) != nil,
                             open: record == nil ? nil : { projects.open(ref, row: row, navigator: navigator) }) {
                PadDesignThumbnail(image: thumbnails.image(pad), version: thumbnails.versions[pad] ?? 0)
            }
            // The listing names the first board; read it again as the design's boards change, then draw that board.
            .task(id: "\(record?.boardCount ?? -1):\(record?.lastActiveAt ?? 0)") {
                await library.refresh()
            }
            .task(id: (summary?.firstBoard?.sha256 ?? "") + "@\(summary?.revision ?? 0)") {
                guard let first = summary?.firstBoard else { return }
                thumbnails.update(pad, path: first.path, size: CGSize(width: first.width, height: first.height),
                                  sha: first.sha256, revision: summary?.revision ?? 0, source: library.source(design))
            }
        }
    }
}

/// Over a Project design's chat or boards: "Part of Acme Pay", that the Project hears when it is done, and Open project. Nothing for
/// a design no Project made, or whose Project this device doesn't list.
struct DesignProjectNote: View {
    let host: UUID
    let designID: DesignID?
    /// The chat's agent, when the design is found by the agent that draws it.
    var agent: AgentID? = nil
    /// Its own side margins; off where the screen's column already has them.
    var inset = true
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let state = hosts.host(host)?.state
        let design = state?.designs.first { design in
            designID.map { design.id == $0 } ?? (agent.map { agent in design.agentID == agent || state?.agents.first { $0.id == agent }?.designID == design.id } ?? false)
        }
        if let project = design?.projectID {
            let ref = LogicalProjectRef(home: .host(host), id: project)
            if let name = projects.model.project(ref)?.name {
                SHLeadFooterCard(symbol: "folder", symbolTint: Color.sh.textSecondary, title: "Part of \(name)",
                                 detail: "The project hears when this design is done.", action: "Open project") {
                    navigator.open(.projects(.project(ref)))
                }
                .padding(.horizontal, inset ? MobileLayout.gutter : 0)
                .padding(.vertical, SH.Space.s)
            }
        }
    }
}

/// The coordinator's references to the designs the Project made: `[words](shepherd-project-task://<projectID>/<taskID>)`.
enum ProjectDesignLinks {
    static func url(_ ref: LogicalProjectRef, task: ProjectTaskID) -> String {
        "\(SHProseTaskLinks.scheme)://\(ref.id.rawValue)/\(task.rawValue)"
    }

    static func table(_ ref: LogicalProjectRef, rows: [ProjectTaskRow]) -> SHProseTaskLinks {
        SHProseTaskLinks(links: Dictionary(rows.filter { $0.drawnDesignID != nil }.map { row in
            (url(ref, task: row.id), SHProseTaskLinks.Link(title: row.title, tone: row.leadTone, card: true))
        }, uniquingKeysWith: { first, _ in first }))
    }

    static func row(_ url: String, ref: LogicalProjectRef, rows: [ProjectTaskRow]) -> ProjectTaskRow? {
        rows.first { $0.drawnDesignID != nil && url == Self.url(ref, task: $0.id) }
    }
}

extension ProjectTaskRow {
    var leadTone: SHLeadTaskCard.Tone {
        switch group {
        case .waiting: .attention
        case .working: .running
        case .stopped: .stopped
        case .resolved: .resolved
        }
    }
}
