import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The Project Files screen's Design system and Designs sections, and the Add sheet (Projects · Designs, "iPhone · Files"). Read from
// and written to the Project's OWNER, where the owner serves them (`logicalProjectDesigns.v1`).

extension MobileProjects {
    /// Linked designs and a design system are offered only where the owner serves them.
    func canLinkDesigns(_ ref: LogicalProjectRef) -> Bool {
        host(ref)?.supports(RemoteProtocol.logicalProjectDesignsCapability) == true
    }
}

/// The two sections, drawn at the top of the Files root.
struct ProjectDesignSections: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @State private var loaded: LogicalProjectDesigns?
    @State private var problem: String?
    @State private var adding = false

    var body: some View {
        Group {
            if let loaded {
                Section("Design system") {
                    if let namespace = loaded.designSystem {
                        let system = loaded.systems.first { $0.namespace == namespace }
                        Button { openSystem(namespace) } label: {
                            row(system?.title ?? namespace, system.map { "\(nativeCount($0.colors, "color")) · \(nativeCount($0.components, "component"))" } ?? "No longer on this project's Mac",
                                symbol: "swatchpalette")
                        }
                        .disabled(system == nil)
                    } else {
                        Button("Choose a design system") { adding = true }
                    }
                }
                Section {
                    if loaded.linked.isEmpty {
                        Text("Link a design so this project's threads can build from it.")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    }
                    ForEach(loaded.linked) { design in
                        Button { open(design) } label: {
                            row(design.name, Self.detail(design, systems: loaded.systems, provenance: true), symbol: "pencil.tip",
                                badge: design.madeHere == true ? "Made here" : nil)
                        }
                        .disabled(!design.available)
                        .swipeActions {
                            Button("Remove", role: .destructive) { remove(design.id, from: loaded) }
                        }
                    }
                } header: {
                    HStack {
                        Text("Designs")
                        Spacer()
                        Button("Add") { adding = true }.textCase(nil)
                    }
                }
            } else if let problem {
                Section("Designs") { Text(problem).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary) }
            } else {
                Section("Designs") { SHBusyLabel("Loading…").frame(maxWidth: .infinity) }
            }
        }
        .task(id: reloadKey) { await reload() }
        .sheet(isPresented: $adding) {
            if let loaded {
                AddProjectDesignsScreen(ref: ref, loaded: loaded) { Task { await reload() } }
            }
        }
    }

    /// The owner's links as last pushed: another device changing them reads them again.
    private var reloadKey: [String] {
        let project = projects.model.project(ref), designs = projects.host(ref)?.state.designs ?? []
        // Each linked design's name as the owner last pushed it: one deleted, restored or renamed reads again.
        let links = project?.linkedDesigns.map { link in link.designID.rawValue + ":" + (designs.first { $0.id == link.designID }?.name ?? "-") } ?? []
        return [projects.host(ref)?.session.map { "\($0)" } ?? ""] + links + [project?.designSystem ?? ""]
    }

    private func row(_ title: String, _ detail: String, symbol: String, badge: String? = nil) -> some View {
        Label {
            HStack(spacing: SH.Space.s) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(title).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                    Text(detail).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                }
                Spacer(minLength: SH.Space.s)
                // "Made here": the Project made this design (Projects · Designs "iPhone · Files").
                if let badge {
                    Text(badge).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                        .padding(.horizontal, SH.Space.s).padding(.vertical, SH.Space.xxs)
                        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                }
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(Color.sh.textSecondary)
        }
    }

    /// `provenance`: a linked design's row says where it came from ("3 boards · just now" for one the Project made, "· linked").
    static func detail(_ design: LogicalProjectDesign, systems: [LogicalProjectDesignSystem], provenance: Bool = false,
                       now: Date = Date()) -> String {
        guard design.available else { return "No longer on this project's Mac" }
        let boards = design.boardCount.flatMap { $0 == 0 ? nil : $0 == 1 ? "1 board" : "\($0) boards" }
        let system = provenance ? nil : design.systemNamespace.map { name in systems.first { $0.namespace == name }?.title ?? name }
        // In the Add designs sheet, a made design's locked tick says why.
        let origin = provenance ? (design.madeHere == true ? ProjectAge.since(design.lastActiveAt, now: now) : "linked")
            : design.madeHere == true ? "made here" : nil
        let line = [boards, system, origin].compactMap { $0 }.joined(separator: " · ")
        return line.isEmpty ? "No boards yet" : line
    }

    private func reload() async {
        do {
            loaded = try await projects.model.designs(ref)
            problem = nil
        } catch {
            problem = switch LogicalProjectsModel.code(error) {
            case "update_required", "unsupported": "Update Shepherd on this project's Mac to link designs."
            default: LogicalProjectsModel.message(error)
            }
        }
    }

    private func open(_ design: LogicalProjectDesign) {
        guard case .host(let host) = ref.home else { return }
        DesignsHooks.open(HostDesignRef(host: host, design: design.id), navigator: navigator)
    }

    private func openSystem(_ namespace: String) {
        guard case .host(let host) = ref.home else { return }
        navigator.open(.designs(.system(host: host, namespace: namespace)))
    }

    private func remove(_ id: DesignID, from loaded: LogicalProjectDesigns) {
        Task {
            if await projects.model.setDesigns(ref, designs: loaded.linked.map(\.id).filter { $0 != id }, system: loaded.designSystem) {
                await reload()
            }
        }
    }
}

/// "Add designs": the design system and a checklist of the owner's designs, saved in one change.
struct AddProjectDesignsScreen: View {
    let ref: LogicalProjectRef
    let loaded: LogicalProjectDesigns
    let saved: () -> Void
    @Environment(MobileProjects.self) private var projects
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [DesignID] = []
    @State private var system: String?
    @State private var saving = false
    @State private var failure: String?

    private var rows: [LogicalProjectDesign] {
        loaded.linked + loaded.candidates.filter { candidate in !loaded.linked.contains { $0.id == candidate.id } }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Design system", selection: $system) {
                        Text("None").tag(String?.none)
                        ForEach(loaded.systems) { Text($0.title).tag(Optional($0.namespace)) }
                    }
                } footer: {
                    Text("Its threads can look at these designs and build from them.")
                }
                Section("Designs") {
                    if rows.isEmpty { Text("There are no designs on this project's Mac yet.").foregroundStyle(Color.sh.textTertiary) }
                    ForEach(rows) { design in
                        Button { toggle(design.id) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                                    Text(design.name).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                                    Text(ProjectDesignSections.detail(design, systems: loaded.systems))
                                        .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                                }
                                Spacer()
                                if chosen.contains(design.id) { Image(systemName: "checkmark").foregroundStyle(Color.sh.textPrimary) }
                            }
                        }
                        // A design this Project made stays filed under it ("Made here"); it is never unticked here.
                        .disabled(!design.available && !chosen.contains(design.id) || design.madeHere == true)
                        .accessibilityAddTraits(chosen.contains(design.id) ? .isSelected : [])
                    }
                }
                if let failure { Text(failure).font(.sh(.caption)).foregroundStyle(Color.sh.failed) }
            }
            .navigationTitle("Add designs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save() }.disabled(saving || (chosen == loaded.linked.map(\.id) && system == loaded.designSystem))
                }
            }
        }
        .onAppear {
            chosen = loaded.linked.map(\.id)
            system = loaded.designSystem
        }
    }

    private func toggle(_ id: DesignID) {
        if let i = chosen.firstIndex(of: id) { chosen.remove(at: i) } else { chosen.append(id) }
    }

    private func save() {
        saving = true
        failure = nil
        Task {
            let ok = await projects.model.setDesigns(ref, designs: chosen, system: system)
            saving = false
            if ok { saved(); dismiss() } else { failure = projects.model.failure?.message ?? "The designs were not saved." }
        }
    }
}
