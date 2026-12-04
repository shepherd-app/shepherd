import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdUI

// A design the Project made (Projects · Designs "2 · The project starts a design", "2 · Done"): its row under Threads, its card in
// the conversation, and where pressing either goes: the design itself, on the Project's owner. Its chat is the design's own.

/// The card: the design's first board as drawn here, its name, and a line that says what it is doing ("Design · Acme web ·
/// Wrote board B") or what it holds ("Design · Acme web · 3 boards · done").
struct ProjectDesignTaskCard: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let row: ProjectTaskRow

    var body: some View {
        let id = row.drawnDesignID ?? DesignID(rawValue: "")
        let record = vm.projectDesignRecord(id, of: ref.home)
        let image = vm.projectDesignThumbnail(id, of: ref.home)
        SHLeadDesignCard(title: record?.name ?? row.title, detail: vm.projectDesignTaskDetail(row, record: record, home: ref.home),
                         hasPreview: image != nil, open: record == nil ? nil : { vm.openProjectRow(ref, row) }) {
            DesignThumbnailSlot(image: image)
        }
        // The picture follows the design: read again whenever its boards change.
        .task(id: "\(record?.boardCount ?? -1):\(record?.lastActiveAt ?? 0)") { vm.projectDesignThumbnailVisible(id, of: ref.home, true) }
        .onDisappear { vm.projectDesignThumbnailVisible(id, of: ref.home, false) }
        // The system's title ("Acme web") is this Mac's catalog's, read once if no page read it yet.
        .task { if ref.home == .local, !vm.designSystems.loaded { await vm.loadDesignSystems() } }
    }
}

extension ShepherdViewModel {
    /// A Project task row's press: a design the Project made opens on the design screen (while its owner serves designs); any other
    /// task, and a design whose owner turned the Design tool off, opens its thread in the pane.
    func openProjectRow(_ ref: LogicalProjectRef, _ row: ProjectTaskRow) {
        if let design = row.drawnDesignID, projectServesDesigns(ref.home), projectDesignRecord(design, of: ref.home) != nil {
            openProjectDesign(design, of: ref)
        } else {
            openProjectTask(row.id)
        }
    }

    func projectServesDesigns(_ home: LogicalProjectHome) -> Bool {
        guard case .host(let id) = projectOwner(home) else { return false }
        return remoteHosts.allConnections.first { $0.id == id }?.supportsDesignCapability(RemoteProtocol.designsCapability) == true
    }

    /// The design as the Project's owner last pushed it; nil while that host's designs aren't here.
    func projectDesignRecord(_ id: DesignID, of home: LogicalProjectHome) -> Design? {
        guard case .host(let hostID) = projectOwner(home) else { return nil }
        return remoteHosts.allConnections.first { $0.id == hostID }?.state.designs.first { $0.id == id }
    }

    /// The Project a design was made by, on the host it lives on: the design screen's breadcrumb and "Part of" note.
    func designProject(_ design: Design, hostID: UUID?) -> LogicalProjectRef? {
        guard let project = design.projectID else { return nil }
        let home: LogicalProjectHome = hostID == nil || hostID == localHost?.id ? .local : .host(hostID!)
        let ref = LogicalProjectRef(home: home, id: project)
        return logicalProjects.project(ref) == nil ? nil : ref
    }

    /// A Project design's brief in its chat: which messages the Project sent (its task's operations), under "From <project>".
    func designProjectBrief(_ design: Design?, hostID: UUID?) -> SHProjectBrief? {
        guard let design, let ref = designProject(design, hostID: hostID), let project = logicalProjects.project(ref),
              let task = project.tasks.first(where: { $0.drawnDesignID == design.id }) else { return nil }
        return SHProjectBrief(from: "From \(project.name)", operations: Set([task.operationID] + [task.nativeDeliveryID].compactMap { $0 }
            + [design.systemNamespace.map { ProjectDesignNaming.restyleOperation(design.id, system: $0) }].compactMap { $0 }))
    }

    /// "Acme web": a design system's title as this Mac knows it, else its name.
    func projectDesignSystemTitle(_ namespace: String, of home: LogicalProjectHome) -> String {
        if case .local = home, let title = designSystems.summary(namespace)?.info.title { return title }
        return namespace
    }

    /// The line under a design task's name: "Design · Acme web · Wrote board B" while it draws, "Design · Acme web · 3 boards · done"
    /// once its turn stops, "Design · needs you" while it asks.
    func projectDesignTaskDetail(_ row: ProjectTaskRow, record: Design?, home: LogicalProjectHome) -> String {
        var parts = ["Design"]
        if let system = record?.systemNamespace { parts.append(projectDesignSystemTitle(system, of: home)) }
        switch row.group {
        case .working:
            parts.append(row.phase == .queued || row.phase == .reserved ? "starting" : workerActivity(row.workerAgentID, home: home) ?? "drawing")
        case .waiting:
            parts.append(row.lead == "Blocked" ? "needs you" : (row.lead ?? "needs you").lowercased())
        case .stopped, .resolved:
            // Its chat answering a canvas comment after the task settled: live, though the Project isn't waiting on it.
            if projectDesignChatWorking(row.workerAgentID, home: home) {
                parts.append(workerActivity(row.workerAgentID, home: home) ?? "drawing")
            } else {
                if let boards = record?.boardCount, boards > 0 { parts.append(nativeCount(boards, "board")) }
                parts.append("done")
            }
        }
        return parts.joined(separator: " · ")
    }

    private func projectDesignChatWorking(_ agent: AgentID, home: LogicalProjectHome) -> Bool {
        guard case .host(let hostID) = projectOwner(home) else { return false }
        return remoteHosts.allConnections.first { $0.id == hostID }?.state.agents.first { $0.id == agent }?.status == .working
    }

    func projectDesignThumbnail(_ id: DesignID, of home: LogicalProjectHome) -> CGImage? {
        guard case .host(let hostID) = projectOwner(home) else { return nil }
        if hostID == localHost?.id { return designRendering.thumbnails.image(id) }
        return remoteDesignRenderings[hostID]?.thumbnails.image(id)
    }

    func projectDesignThumbnailVisible(_ id: DesignID, of home: LogicalProjectHome, _ visible: Bool) {
        guard case .host(let hostID) = projectOwner(home) else { return }
        designThumbnailVisibility(hostID == localHost?.id ? .local(id) : .remote(RemoteDesignRef(hostID: hostID, designID: id)), visible: visible)
    }
}

/// Above a Project design's chat (Projects · Designs "2 · A project design open"): "Part of Acme Pay", that the Project hears when it
/// is done, and Open project. Nothing for a design no Project made, or whose Project this Mac doesn't list.
struct DesignProjectNote: View {
    var vm: ShepherdViewModel
    let designID: DesignID
    /// The design's host, nil for this Mac's own.
    var hostID: UUID? = nil

    var body: some View {
        let design = hostID.flatMap { id in vm.remoteHosts.allConnections.first { $0.id == id }?.state.designs.first { $0.id == designID } }
            ?? (hostID == nil ? vm.design(designID) : nil)
        if let design, let ref = vm.designProject(design, hostID: hostID), let project = vm.logicalProjects.project(ref) {
            SHLeadFooterCard(symbol: "folder", symbolTint: Color.sh.textSecondary, title: "Part of \(project.name)",
                             detail: "The project hears when this design is done.", action: "Open project") {
                vm.openLogicalProject(ref)
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.top, SH.Space.m)
        }
    }
}
