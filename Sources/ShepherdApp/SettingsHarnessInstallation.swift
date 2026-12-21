import Foundation
import ShepherdUI
import SwiftUI

extension HarnessInstallState {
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

    var body: some View {
        let state = manager.state(id)
        if let row = settings.harnessRows.first(where: { $0.id == id }) {
            SettingsGroup(title: "") {
                SettingsRow(title: row.name, subtitle: state.version.map { "\($0) installed on this Mac" } ?? state.downloadDetail, problem: state.error) {
                    HStack(spacing: SH.Space.m) {
                        if state.busy { ProgressView().controlSize(.small).accessibilityLabel("Managing \(row.name)") }
                        if state.version != nil {
                            SettingsSwitch(label: row.name, isOn: Binding(get: { row.on }, set: { settings.harnesses[id] = $0 }))
                        } else if state.available != nil {
                            Button("Install") { manager.install(id) }
                                .buttonStyle(.sh(.bold, size: .s)).accessibilityLabel("Install \(row.name)")
                        } else if !state.busy {
                            Button("Try again") { manager.refresh() }.buttonStyle(.sh(.secondary, size: .s))
                        }
                    }
                }
                if let installed = state.version {
                    if let offered = state.available, offered != installed {
                        SettingsRow(title: "Version \(offered) available") {
                            HStack(spacing: SH.Space.s) {
                                releaseNotes(state.notes)
                                Button("Update") { manager.install(id) }.buttonStyle(.sh(.bold, size: .s))
                            }
                        }
                    } else {
                        SettingsRow(title: state.available == installed && state.error == nil ? "Up to date" : "Updates") {
                            HStack(spacing: SH.Space.s) {
                                releaseNotes(state.notes)
                                Button("Check for updates") { manager.refresh() }.buttonStyle(.sh(.secondary, size: .s))
                                if state.available == installed {
                                    Button("Reinstall") { manager.install(id) }.buttonStyle(.sh(.secondary, size: .s))
                                }
                            }
                        }
                    }
                    let automatic = "Install compatible updates automatically"
                    SettingsRow(title: automatic) {
                        SettingsSwitch(label: automatic, isOn: Binding(get: { state.automatic }, set: { manager.setAutomatic($0, for: id) }))
                    }
                }
            }
            .disabled(state.busy)
            .task { manager.refresh() }
        }
    }

    @ViewBuilder private func releaseNotes(_ notes: String?) -> some View {
        if let notes, !notes.isEmpty {
            Button("Release notes") { showingNotes = true }
                .buttonStyle(.sh(.ghost, size: .s))
                .popover(isPresented: $showingNotes) {
                    ScrollView {
                        Text(verbatim: notes).textSelection(.enabled).font(.sh(.ui))
                            .foregroundStyle(Color.sh.textPrimary).padding(SH.Space.l)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: AppLayout.instructionsHistoryPopoverWidth, height: AppLayout.instructionsHistoryPopoverMaxHeight)
                }
        }
    }
}

struct HarnessInstallationActions: View {
    let manager: HarnessManager
    let id: String
    let name: String
    @State private var confirming = false

    var body: some View {
        let state = manager.state(id)
        let retention = "Uninstalling keeps your accounts and threads."
        SettingsGroup(title: "Manage installation", footnote: retention) {
            SettingsActionRow {
                if let previous = state.previous {
                    Button("Roll back to \(previous)") { manager.rollback(id) }.buttonStyle(.sh(.secondary, size: .s))
                }
                Button("Uninstall…") { confirming = true }.buttonStyle(.sh(.danger, size: .s))
            }
        }
        .disabled(state.busy)
        .alert("Uninstall \(name) from this Mac?", isPresented: $confirming) {
            Button("Uninstall", role: .destructive) { manager.uninstall(id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(retention) }
    }
}
