import PhotosUI
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A space's icon: what the sidebar draws, and where to choose another. Absent on a host that can't save one.
/// A host that is away keeps the row and its chooser's host view, with the choosing off.
struct SpaceIconRow: View {
    let store: SettingsStore
    let hostID: UUID
    /// Nil on a route saved before it said: `directory` finds the space.
    let space: SpaceID?
    let directory: String
    @State private var items: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        if let host = store.hosts.first(where: { $0.id == hostID }), host.capabilities.contains(RemoteProtocol.spaceIconCapability),
           let state = store.mobileHost(hostID)?.state, let icon = SpaceIconFacts(in: state, where: { row in space.map { row.id == $0 } ?? (row.path == directory) }) {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                SHListCard {
                    SettingsControlRow("Icon", note: icon.chosen ? "`\(icon.source)`" : icon.source) {
                        SHSpaceIcon(space: icon.name, png: icon.png, size: MobileLayout.settingsSpaceIcon)
                            .accessibilityHidden(true)
                        menu(icon)
                            .disabled(busy || !host.isConnected)
                            .opacity(host.isConnected ? 1 : SHListMetrics.dimmedOpacity)
                    }
                }
                if !host.isConnected {
                    SettingsFootnote("Reconnect to save changes.")
                } else if let problem {
                    SettingsFootnote(problem, tone: .failed)
                }
            }
            .photosPicker(isPresented: $choosingPhotos, selection: $items, maxSelectionCount: 1, matching: .images)
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                save(to: icon.space) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try? Data(contentsOf: url)
                }
            }
            .onChange(of: host.isConnected) { _, connected in
                if !connected { (choosingPhotos, choosingFiles) = (false, false) }
            }
            .onChange(of: items) { _, picked in
                guard let item = picked.first else { return }
                items = []
                save(to: icon.space) { try? await item.loadTransferable(type: Data.self) }
            }
        }
    }

    private func menu(_ icon: SpaceIconFacts) -> some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            Button("Files", systemImage: "folder") { choosingFiles = true }
            if icon.chosen {
                Divider()
                Button("Use Project’s Icon", systemImage: "arrow.uturn.backward") { send(nil, to: icon.space) }
            }
        } label: {
            SettingsMenuLabel("Choose")
                .frame(minHeight: SH.Height.touch)
        }
        .accessibilityLabel("Choose an icon for \(icon.name)")
    }

    private func save(to space: SpaceID, read: @escaping @Sendable () async -> Data?) {
        busy = true
        Task {
            let png = await Task.detached(priority: .userInitiated) { await read().flatMap(SpaceIconImage.png) }.value
            busy = false
            guard let png else { problem = "That image can’t be used as an icon."; return }
            send(png, to: space)
        }
    }

    private func send(_ png: Data?, to space: SpaceID) {
        guard !busy, let client = store.hosts.first(where: { $0.id == hostID })?.client as? RemoteHostClient else { return }
        busy = true
        problem = nil
        Task {
            do { try await client.setSpaceIcon(png, spaceID: space) } catch { problem = SpaceLifecyclePresentation.problem(error) }
            busy = false
        }
    }
}
