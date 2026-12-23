import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Designs and design systems are the same on every Mac of the fleet (`fleet.designs.v2`): they sync as units of the fleet's
// own sync (`FleetDesignsSource`), so an agent here lists, reads and changes them, and a piece of one goes into a thread here,
// from this Mac's copy, with the Mac that made it asleep. A Mac on an older Shepherd doesn't hold them: it is named, never
// waited on.

extension SessionServer {
    /// The source that keeps this Mac's designs and design systems the fleet's. Server queue.
    func fleetDesignsSource() -> FleetDesignsSource {
        let designs = self.designs, systems = designSystems
        let host = FleetDesignsSource.Host(
            designs: { [weak self] in self?.store.state.designs ?? [] },
            deleting: { [weak self] id in self?.isDeletingDesign(id) == true },
            mutate: { [weak self] change in try self?.mutateState { change(&$0.designs) } },
            delete: { [weak self] id in
                Task { [weak self] in
                    do { try await self?.deleteDesign(id, undoable: false) } catch {
                        ShepherdLog.warning("fleet: couldn't delete design \(id.rawValue) another Mac deleted: \(error)")
                    }
                }
            },
            designFiles: { [weak self] id, files in
                designs.applyFleetFiles(id, files) { result in
                    switch result {
                    case .success(true):
                        Task { [weak self] in
                            await self?.designFilesReplaced(id)
                            if files.keys.contains("comments.json") { await self?.designCommentsChanged(id) }
                            if files.keys.contains("thread-notes.json") { self?.designNotesChanged(id) }
                        }
                    case .success(false): break
                    case .failure(let error): ShepherdLog.warning("fleet: couldn't write design \(id.rawValue)'s files: \(error)")
                    }
                }
            },
            systemFiles: { [weak self] namespace, files in
                systems.applyFleetFiles(namespace, files) { error in
                    if let error { ShepherdLog.warning("fleet: couldn't write design system \(namespace): \(error)") }
                    self?.designSystemsDidChange()
                }
            },
            later: { [weak self] body in self?.queue.async(execute: body) })
        return FleetDesignsSource(host: host, designs: designs.directory, systems: systems.directory)
    }

    /// Why designs on another Mac of the fleet aren't here: each connected Mac on a Shepherd that doesn't share them. Server queue.
    func fleetDesignNotes() -> [String] {
        guard let fleet else { return [] }
        return fleet.dispatch.peers().compactMap { member in
            guard member.connected, fleet.dispatch.capabilities(of: member.hostID)?.contains(RemoteProtocol.fleetDesignsCapability) != true else {
                return nil
            }
            return "\(member.name) runs an older Shepherd, so its designs aren't shared with this Mac. Update Shepherd on \(member.name)."
        }
    }

    /// A thread Fleet started here for another Mac: its first message, the task with the design pieces the person sent it with,
    /// resolved against this Mac's copy of each design once pi serves. A design made moments ago may still be on its way here:
    /// its absence is waited out for a while, as pi's start is.
    func sendFleetDesignReferences(_ references: [String], text: String, to agentID: AgentID) async throws {
        let attached = try references.map { raw -> NativeAttachedReference in
            guard let reference = DesignReference(string: raw) else { throw DesignReferenceError.invalid(raw) }
            return NativeAttachedReference(reference: reference, label: reference.label ?? reference.string)
        }
        let deadline = ContinuousClock.now + Self.fleetDesignArrival
        while true {
            do {
                return try await NativeReferenceSend.send(attached, text: text) { try await self.nativeThread(agentID: agentID, request: $0) }
            } catch RemoteHostClientError.rejected(let code, _) where Self.notHereYet.contains(code) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
            } catch RemoteHostClientError.rejected(_, let message) {
                throw NativeReferenceSend.Failure(message)
            }
        }
    }

    /// How long a thread's design pieces wait for a design another Mac made to arrive here.
    static let fleetDesignArrival: Duration = .seconds(60)
    private static let notHereYet: Set<String> = ["no_such_design", "no_such_board", "no_such_page", "no_such_element"]
}
