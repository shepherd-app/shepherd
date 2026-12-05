import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdUI

// The Files tab's Design system and Designs sections, and the Add designs sheet (Projects · Designs, "1 · Files" and
// "1 · Add designs"). Everything is read from and written to the Project's OWNER: a design ID here names a design there.

/// What the sections show, loaded from the owner. A slow answer for a Project the person left never replaces the one shown.
@MainActor @Observable
final class LogicalProjectDesignsModel {
    enum State: Equatable {
        case loading
        case loaded(LogicalProjectDesigns)
        case failed(String)
    }
    private(set) var state: State = .loading
    @ObservationIgnored private var serial = 0

    func load(_ ref: LogicalProjectRef, via model: LogicalProjectsModel, quietly: Bool = false) async {
        serial += 1
        let mine = serial
        if !quietly { state = .loading }
        do {
            let designs = try await model.designs(ref)
            guard mine == serial else { return }
            state = .loaded(designs)
        } catch {
            guard mine == serial, !quietly else { return }
            state = .failed(LogicalProjectDesignsModel.message(error))
        }
    }

    static func message(_ error: Error) -> String {
        switch LogicalProjectsModel.code(error) {
        case "update_required", "unsupported": "Update Shepherd on this project's Mac to link designs."
        case "disconnected": "The host is not connected."
        default: LogicalProjectsModel.message(error)
        }
    }

    /// "3 boards · Acme web", "Deleted from this Mac".
    /// `provenance`: a linked design's row says where it came from ("drawn here just now", "linked").
    static func detail(_ design: LogicalProjectDesign, systems: [LogicalProjectDesignSystem], provenance: Bool = false,
                       now: Date = Date()) -> String {
        guard design.available else { return "No longer on this project's Mac" }
        let boards = design.boardCount.flatMap { $0 == 0 ? nil : $0 == 1 ? "1 board" : "\($0) boards" }
        let system = design.systemNamespace.map { name in systems.first { $0.namespace == name }?.title ?? name }
        // In the Add designs sheet, a made design's locked tick says why.
        let origin = provenance ? (design.madeHere == true ? "drawn here " + Self.since(design.lastActiveAt, now: now) : "linked")
            : design.madeHere == true ? "made here" : nil
        return [boards, system, origin].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "No boards yet"
    }

    /// "just now", "5m ago", "2h ago", "3d ago".
    static func since(_ milliseconds: Double, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince1970 - milliseconds / 1000)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }

    /// "14 colors · 9 components".
    static func systemDetail(_ system: LogicalProjectDesignSystem) -> String {
        "Design system · \(nativeCount(system.colors, "color")) · \(nativeCount(system.components, "component"))"
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The two sections above the Project's files.
struct LogicalProjectDesignSections: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    @State private var designs = LogicalProjectDesignsModel()
    @State private var adding: AddProjectDesignsDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            switch designs.state {
            case .loading:
                SHLeadSectionTitle("Designs")
                Text("Loading designs…").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                    .padding(.horizontal, SH.Space.m)
            case .failed(let message):
                SHLeadSectionTitle("Designs")
                Text(message).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, SH.Space.m)
            case .loaded(let loaded):
                systemSection(loaded)
                SHLeadSectionTitle("Designs", count: loaded.linked.count, action: ("Add design…", { begin(loaded) }))
                    .padding(.top, SH.Space.m)
                if loaded.linked.isEmpty {
                    Text("Link a design so this project's threads can build from it.")
                        .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                        .padding(.horizontal, SH.Space.m)
                }
                ForEach(loaded.linked) { design in
                    SHLeadDesignRow(name: design.name, detail: LogicalProjectDesignsModel.detail(design, systems: loaded.systems, provenance: true),
                                    badge: design.madeHere == true ? "Made here" : nil,
                                    available: design.available) { vm.openProjectDesign(design.id, of: ref) }
                        .equatable()
                        .contextMenu {
                            Button("Remove from Project") { remove(design.id, from: loaded) }
                        }
                }
            }
        }
        .task(id: ref) { await designs.load(ref, via: vm.logicalProjects) }
        // Another device (or the owner's coordinator) changed the links: read them again without blanking the sections.
        .onChange(of: linkChange) { Task { await designs.load(ref, via: vm.logicalProjects, quietly: true) } }
        .sheet(item: $adding) { shown in
            AddProjectDesignsSheet(vm: vm, ref: ref, project: project, draft: shown) { saved in
                adding = nil
                if saved { Task { await designs.load(ref, via: vm.logicalProjects, quietly: true) } }
            }
            .dialogSheetFrame()
        }
    }

    /// The links, and each linked design's name as the owner last pushed it: a design deleted, restored or renamed elsewhere reads
    /// again, so a gone design never stays openable here.
    private var linkChange: [String] {
        project.linkedDesigns.map { $0.designID.rawValue + ":" + (vm.projectDesignName($0.designID, of: ref.home) ?? "-") }
            + [project.designSystem ?? ""]
    }

    @ViewBuilder private func systemSection(_ loaded: LogicalProjectDesigns) -> some View {
        SHLeadSectionTitle("Design system", action: (loaded.designSystem == nil ? "Choose…" : "Change", { begin(loaded) }), actionSymbol: nil)
        if let namespace = loaded.designSystem {
            let system = loaded.systems.first { $0.namespace == namespace }
            SHLeadDesignRow(name: system?.title ?? namespace,
                            detail: system.map(LogicalProjectDesignsModel.systemDetail) ?? "No longer on this project's Mac",
                            available: system != nil, hint: "Opens the design system") { vm.openProjectDesignSystem(namespace, of: ref) }
                .equatable()
        } else {
            Text("New screens follow the design system you choose.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .padding(.horizontal, SH.Space.m)
        }
    }

    private func begin(_ loaded: LogicalProjectDesigns) {
        adding = AddProjectDesignsDraft(loaded: loaded)
    }

    private func remove(_ id: DesignID, from loaded: LogicalProjectDesigns) {
        Task {
            if await vm.logicalProjects.setDesigns(ref, designs: loaded.linked.map(\.id).filter { $0 != id }, system: loaded.designSystem) {
                await designs.load(ref, via: vm.logicalProjects, quietly: true)
            } else if let failure = vm.logicalProjects.failure?.message { vm.remoteActionError = failure }
        }
    }
}

/// The Add sheet's choices: which designs are linked, and the system. Starts from what the owner said is linked now.
struct AddProjectDesignsDraft: Identifiable, Equatable {
    let id = UUID()
    let loaded: LogicalProjectDesigns
    var chosen: [DesignID]
    var system: String?
    var saving = false
    var failure: String?

    init(loaded: LogicalProjectDesigns) {
        self.loaded = loaded
        chosen = loaded.linked.map(\.id)
        system = loaded.designSystem
    }

    /// Linked designs first (one gone from the owner too, so it can be unticked), then every other design the owner has.
    var rows: [LogicalProjectDesign] {
        loaded.linked + loaded.candidates.filter { candidate in !loaded.linked.contains { $0.id == candidate.id } }
    }

    var changed: Bool { chosen != loaded.linked.map(\.id) || system != loaded.designSystem }

    mutating func toggle(_ id: DesignID) {
        if let i = chosen.firstIndex(of: id) { chosen.remove(at: i) } else { chosen.append(id) }
    }
}

/// "Add designs to Acme Pay": tick the designs this Project's threads may read and build from, and choose its design system.
struct AddProjectDesignsSheet: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    /// The sheet's own choices, from what the owner said is linked when it opened.
    @State var draft: AddProjectDesignsDraft
    /// Closes the sheet; true once the owner saved.
    let dismiss: (Bool) -> Void

    var body: some View {
        DialogSheet(
            title: "Add designs to \(project.name)",
            subtitle: "Its threads can look at these designs and build from them. Only a design's own chat changes it on its own.",
            status: draft.failure,
            actions: [
                DialogAction("Cancel", kind: .cancel) { if !draft.saving { dismiss(false) } },
                DialogAction(draft.saving ? "Saving…" : "Done", kind: .prominent, isEnabled: draft.changed && !draft.saving) { save() },
            ]
        ) {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                SHPopupMenu(systemTitle) {
                    Button("None") { draft.system = nil }
                    ForEach(draft.loaded.systems) { system in Button(system.title) { draft.system = system.namespace } }
                }
                .shHelp("Design system")
                .accessibilityLabel("Design system")
                if draft.rows.isEmpty {
                    Text("There are no designs on this project's Mac yet.")
                        .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                } else {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: SH.Space.s) {
                            ForEach(draft.rows) { design in
                                Toggle(isOn: Binding(get: { draft.chosen.contains(design.id) }, set: { _ in draft.toggle(design.id) })) {
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(design.name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                                        Text(LogicalProjectDesignsModel.detail(design, systems: draft.loaded.systems))
                                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                                    }
                                }
                                .toggleStyle(.shCheckbox)
                                // A design this Project made stays filed under it ("Made here"); it is never unticked here.
                                .disabled(!design.available && !draft.chosen.contains(design.id) || design.madeHere == true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: AppLayout.projectDesignsListHeight)
                }
            }
            .padding(.horizontal, SHDialogMetrics.inset)
            .padding(.bottom, SH.Space.l)
        }
    }

    private var systemTitle: String {
        guard let system = draft.system else { return "No design system" }
        return draft.loaded.systems.first { $0.namespace == system }?.title ?? system
    }

    private func save() {
        draft.saving = true
        draft.failure = nil
        let designs = draft.chosen, system = draft.system
        Task {
            let ok = await vm.logicalProjects.setDesigns(ref, designs: designs, system: system)
            draft.saving = false
            if ok { dismiss(true) } else { draft.failure = vm.logicalProjects.failure?.message ?? "The designs were not saved." }
        }
    }
}

extension ShepherdViewModel {
    /// Whether the Project's owner links designs (`logicalProjectDesigns.v1`, served while its Design tool is on).
    func projectCanLinkDesigns(_ home: LogicalProjectHome) -> Bool {
        guard case .host(let id) = projectOwner(home) else { return false }
        // Through `supportsDesignCapability`: the connection's designs availability is observed, so turning the Design tool off
        // or on redraws an open Files tab (the capability set alone is not).
        return remoteHosts.allConnections.first { $0.id == id }?.supportsDesignCapability(RemoteProtocol.logicalProjectDesignsCapability) == true
    }

    /// The overview's Designs row: the pane open on its Files tab, where designs are linked.
    func showLogicalProjectFiles(_ ref: LogicalProjectRef) {
        logicalProjectPaneOpen = true
        logicalProjectPaneTask = nil
        logicalProjectPaneTab = .files
    }

    /// A linked design's row: this Mac's own opens as any design does; a paired Mac's through that host.
    func openProjectDesign(_ id: DesignID, of ref: LogicalProjectRef) {
        guard case .host(let hostID) = projectOwner(ref.home) else { return }
        if hostID == localHost?.id { openDesign(id) } else { openRemoteDesign(RemoteDesignRef(hostID: hostID, designID: id)) }
    }

    /// A design's name as the Project's owner last pushed it; nil while that host's designs aren't here (an older or disconnected one).
    func projectDesignName(_ id: DesignID, of home: LogicalProjectHome) -> String? {
        guard case .host(let hostID) = projectOwner(home) else { return nil }
        return remoteHosts.allConnections.first { $0.id == hostID }?.state.designs.first { $0.id == id }?.name
    }

    func openProjectDesignSystem(_ namespace: String, of ref: LogicalProjectRef) {
        guard case .host(let hostID) = projectOwner(ref.home) else { return }
        openRemoteDesignSystem(RemoteSystemRef(hostID: hostID, namespace: namespace))
    }
}
