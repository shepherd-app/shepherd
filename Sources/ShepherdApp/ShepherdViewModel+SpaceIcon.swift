import SwiftUI
import UniformTypeIdentifiers
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// A space on one host: hosts of a fleet share space IDs.
struct SpaceIconTarget: Equatable {
    var host: UUID
    var space: SpaceID
}

extension ShepherdViewModel {
    /// The icon of a space on a host (nil: This Mac's) that is connected and lets this Mac change it.
    func spaceIcon(host: UUID?, where matches: (Space) -> Bool) -> (target: SpaceIconTarget, facts: SpaceIconFacts)? {
        let connection = host.map { id in remoteHosts.allConnections.first { $0.id == id } } ?? localHost
        guard let connection, connection.phase == .connected, connection.supportsSpaceIcon,
              let facts = SpaceIconFacts(in: connection.state, where: matches) else { return nil }
        return (SpaceIconTarget(host: connection.id, space: facts.space), facts)
    }

    func chooseSpaceIcon(_ target: SpaceIconTarget) {
        spaceIconTarget = target
        pickingSpaceIcon = true
    }

    /// Saves the image at `url` as the space's icon.
    func setSpaceIcon(_ target: SpaceIconTarget, file url: URL) async {
        do {
            let png = try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data: Data
                do { data = try Data(contentsOf: url, options: .mappedIfSafe) }
                catch { throw ProjectFileError("unreadable_icon", "“\(url.lastPathComponent)” couldn’t be read.") }
                guard let png = SpaceIconFile.prepared(data, name: url.lastPathComponent) else {
                    throw ProjectFileError("invalid_icon", "“\(url.lastPathComponent)” can’t be used as an icon. Try a PNG.")
                }
                return png
            }.value
            try await remoteHosts.setSpaceIcon(png, on: target)
        } catch { fail("Couldn’t set the icon", error) }
    }

    /// Back to the icon the project keeps, or the initials.
    func resetSpaceIcon(_ target: SpaceIconTarget) async {
        do { try await remoteHosts.setSpaceIcon(nil, on: target) } catch { fail("Couldn’t reset the icon", error) }
    }
}

/// Space Icon ▸, in the menus of a thread and of its space. Absent when the host can't change it.
struct SpaceIconMenu: View {
    let vm: ShepherdViewModel
    /// Nil: This Mac.
    var host: UUID?
    let space: SpaceID?

    var body: some View {
        if let space, let icon = vm.spaceIcon(host: host, where: { $0.id == space }) {
            Menu("Space Icon") {
                Button("Choose Image…") { vm.chooseSpaceIcon(icon.target) }
                if icon.facts.chosen {
                    Button("Use Project’s Icon") { Task { await vm.resetSpaceIcon(icon.target) } }
                }
            }
        }
    }
}

/// The file panel behind Choose Image….
struct SpaceIconImporter: ViewModifier {
    @Bindable var vm: ShepherdViewModel

    func body(content: Content) -> some View {
        content.fileImporter(isPresented: $vm.pickingSpaceIcon, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result, let target = vm.spaceIconTarget else { return }
            Task { await vm.setSpaceIcon(target, file: url) }
        }
    }
}
