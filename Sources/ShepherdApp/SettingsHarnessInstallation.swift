import Foundation
import ShepherdUI
import SwiftUI

extension HarnessInstallState {
    func detail(for id: String) -> String {
        if id == "muse", version == nil, !busy { return "Download directly from Meta" }
        if let maker = HarnessManager.makers[id]?.maker, version == nil, !busy { return "Download the latest release directly from \(maker)" }
        return downloadDetail
    }

    /// A catalog size describes the offered download, not a different version on disk.
    var downloadDetail: String {
        if let version, version != available { return version }
        guard let offered = available else { return busy ? "Checking for releases…" : "No compatible release available" }
        guard let bytes else { return offered }
        return "\(offered) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
    }
}

/// The local installation card. Account controls live on the page only while the harness is installed.
struct HarnessInstallationCard: View {
    let manager: HarnessManager
    let settings: AppSettings
    let id: String
    @State private var showingNotes = false
    @State private var confirming = false

    var body: some View {
        let state = manager.state(id)
        if let row = settings.harnessRows.first(where: { $0.id == id }) {
            SettingsGroup(title: "") {
                SettingsRow(title: row.name, subtitle: state.version.map { "\($0) installed on this Mac" } ?? state.detail(for: id), problem: state.error) {
                    if state.version != nil {
                        SettingsSwitch(label: row.name, isOn: Binding(get: { row.on }, set: { settings.harnesses[id] = $0 }))
                    } else if let busy = state.busyTitle(row.name) {
                        SHBusyLabel(busy).frame(minHeight: SH.Height.controlS)
                    } else if manager.canInstall(id) {
                        Button("Install") { manager.install(id) }
                            .buttonStyle(.sh(.bold, size: .s)).accessibilityLabel("Install \(row.name)")
                    } else {
                        Button("Try again") { manager.refresh() }.buttonStyle(.sh(.secondary, size: .s))
                    }
                }
                if let installed = state.version {
                    let update = state.available.flatMap { installed.compare($0, options: .numeric) == .orderedAscending ? $0 : nil }
                    let status = update.map { "Version \($0) available" }
                        ?? (state.available == installed && state.error == nil ? "Up to date" : "Updates")
                    SettingsRow(title: status) {
                        HStack(spacing: 0) {
                            if let busy = state.busyTitle(row.name) {
                                SHBusyLabel(busy).frame(minHeight: SH.Height.controlS)
                            } else {
                                Menu("Manage installation") {
                                    if let update {
                                        Button("Update to \(update)") { manager.install(id) }
                                    }
                                    Button("Check for updates") { manager.refresh() }
                                    if let notes = state.notes, !notes.isEmpty {
                                        Button("Release notes") { showingNotes = true }
                                    }
                                    Divider()
                                    if state.available == installed {
                                        Button("Reinstall") { manager.install(id) }
                                    }
                                    if let previous = state.previous {
                                        Button("Roll back to \(previous)") { manager.rollback(id) }
                                    }
                                    Button("Uninstall…", role: .destructive) { confirming = true }
                                }
                                .menuStyle(.button).buttonStyle(.sh(.secondary, size: .s)).fixedSize()
                            }
                        }
                        .popover(isPresented: $showingNotes) {
                            ScrollView {
                                Text(verbatim: state.notes ?? "").textSelection(.enabled).font(.sh(.ui))
                                    .foregroundStyle(Color.sh.textPrimary).padding(SH.Space.l)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(width: AppLayout.instructionsHistoryPopoverWidth, height: AppLayout.instructionsHistoryPopoverMaxHeight)
                        }
                        .alert("Uninstall \(row.name) from this Mac?", isPresented: $confirming) {
                            Button("Uninstall", role: .destructive) { manager.uninstall(id) }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text("Uninstalling keeps your accounts and threads.") }
                    }
                    if !HarnessManager.updatesByClick(id) {
                        let automatic = "Install compatible updates automatically"
                        SettingsRow(title: automatic) {
                            SettingsSwitch(label: automatic, isOn: Binding(get: { state.automatic }, set: { manager.setAutomatic($0, for: id) }))
                        }
                    }
                }
            }
            .disabled(state.busy)
            .task { manager.refresh() }
        }
    }
}
