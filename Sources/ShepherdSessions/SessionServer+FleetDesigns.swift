import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The designs and design systems of every Mac in the fleet, for the agents on any of them
// (`fleet.designs.v1`). A design stays on the Mac that made it: when an agent here lists designs,
// reads one this Mac doesn't hold, or is sent a piece of one, this host asks the Mac that holds it
// over the fleet's link to it, which answers from its own store with the reads its own agents get.
// Nothing is synced and nothing is written on the other Mac; a copy a send keeps lives here, as a
// copy of this Mac's own design does. A Mac on an older Shepherd, asleep, or with its Design tool
// off is named in what the agent reads, never waited on past the request's timeout.

/// Which Mac of the fleet holds each design an agent here last saw listed, so a read goes straight
/// to it. Design ids are unique across Macs.
final class FleetDesignDirectory: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [DesignID: UUID] = [:]

    func owner(of id: DesignID) -> UUID? { lock.withLock { owners[id] } }

    func record(_ listing: [FleetDesignSummary]) {
        lock.withLock { for design in listing { owners[design.id] = design.macID } }
    }
}

/// A Mac of the fleet and the link this one has to it, when it has one.
struct FleetDesignMac: @unchecked Sendable {
    var id: UUID
    var name: String
    var link: RemoteHostClient?
}

extension SessionServer {
    /// How long a listing or a read waits for another Mac; a copy waits longer (that Mac's app draws it).
    static let fleetDesignReadTimeout: TimeInterval = 15
    static let fleetDesignCopyTimeout: TimeInterval = 90
    /// A copy holds at most this many files (a whole design's boards with their pictures and pages).
    static let fleetDesignCopyMaxFiles = 64

    // MARK: Answering another Mac

    /// Server queue: another Mac of the fleet reads this one's designs for its agent, over a connection
    /// either Mac opened. Answers with what this Mac's own agents read; refused while the Design tool is off.
    func serveFleetDesign(id: Int, _ request: FleetDesignRequest, from peer: UUID,
                          reply: @escaping @Sendable (RemoteReply) -> Void) {
        // A host standing in for an older Mac (tests) answers as one would: it doesn't take the request.
        guard advertisedCapabilities.contains(RemoteProtocol.fleetDesignsCapability) else {
            return reply(.error(id: id, code: "update_required", message: "Update Shepherd on that Mac to read its designs from here."))
        }
        guard designsServed else {
            return reply(.error(id: id, code: RemoteDesignCode.off, message: "The Design tool is off on that Mac."))
        }
        Task.detached { [weak self] in
            guard let self else { return }
            let answer: RemoteReply
            do {
                answer = .fleetDesign(id: id, result: try await self.answerFleetDesign(request, from: peer))
            } catch let error as DesignReferenceError {
                answer = .error(id: id, code: error.code, message: error.message)
            } catch {
                let refusal = RemoteDesignRefusal(error)
                answer = .error(id: id, code: refusal.code, message: refusal.message)
            }
            // A link carries one frame of at most 1 MiB: a board too large for it is refused, never cut.
            if let encoded = try? NDJSON.encode(answer), encoded.count - 1 <= NDJSON.maxPayloadBytes {
                reply(answer)
            } else {
                reply(.error(id: id, code: "too_large", message: "That answer is larger than a link between Macs carries."))
            }
        }
    }

    private func answerFleetDesign(_ request: FleetDesignRequest, from peer: UUID) async throws -> FleetDesignResult {
        let state = self.state
        func design(_ id: DesignID) throws {
            // A design being built as a design system isn't a design to read; its system is, once written.
            guard state.designs.contains(where: { $0.id == id && !$0.buildsSystem }) else { throw SessionServerError.noSuchDesign(id) }
        }
        switch request {
        case .list:
            let designs = state.designs.filter { !$0.buildsSystem }.sorted { $0.lastActiveAt > $1.lastActiveAt }
            return .listing(designs: designs, systems: await designSystemSummaries())
        case .read(let id, let path):
            try design(id)
            if let path { return .board(try await designBoard(id, path: try DesignPath.validate(path))) }
            var snapshot = try await designSnapshot(id)
            snapshot.threadNotesWarning = nil
            return .design(snapshot)
        case .systems(let id):
            try design(id)
            return .systems(try await designSystemListing(id))
        case .system(let namespace):
            return .system(try await designSystem(namespace))
        case .pin(let reference):
            // Only this Mac's own design: a Mac never passes another's question on.
            guard reference.host == .local else { throw DesignReferenceError.remote }
            try design(reference.designID)
            let pinned = try await DesignReferenceService(server: self).prepare(reference, state: state)
            return .pinned(RemoteDesignReferencePin(
                reference: pinned.reference, label: pinned.reference.label, design: pinned.design, boardTitle: pinned.boardTitle,
                pageTitle: pinned.pageTitle, elementLabel: pinned.elementLabel, elementName: pinned.elementName,
                width: pinned.width, height: pinned.height, outline: pinned.outline))
        case .referenceCopy(let reference):
            guard reference.host == .local else { throw DesignReferenceError.remote }
            try design(reference.designID)
            let holder = Self.fleetCopyHolder(peer)
            let kept = try await DesignReferenceService(server: self).capture(reference, for: holder, state: state, at: Self.nowMilliseconds())
            guard let folder = designReferencePayloads.folder(for: holder, payload: kept.payload.id) else { throw DesignReferenceError.noCopy }
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0 != DesignReferencePayload.manifestName && !$0.hasPrefix(".") }.sorted()
            return .referenceCopy(copyID: kept.payload.id, payload: kept.payload, files: files)
        case .referenceFile(let copyID, let name, let offset):
            let holder = Self.fleetCopyHolder(peer)
            guard offset >= 0 else { throw RemoteDesignRefusal.badOffset(offset, size: nil) }
            guard DesignReferencePayloadStore.isSegment(name), let folder = designReferencePayloads.folder(for: holder, payload: copyID),
                  let piece = try await referencePictureReader.piece(file: folder.appendingPathComponent(name), root: folder, offset: offset) else {
                throw RemoteDesignRefusal(RemoteDesignCode.noSuchFile, "That copy has no \(name).")
            }
            return .chunk(piece)
        case .referenceDone(let copyID):
            await designReferencePayloads.remove(agentID: Self.fleetCopyHolder(peer), payloads: [copyID])
            return .ok
        }
    }

    /// Where this Mac keeps the copies it makes for `peer` until that Mac has them: never an agent's, so
    /// the next start removes any it didn't take.
    static func fleetCopyHolder(_ peer: UUID) -> AgentID { AgentID(rawValue: "fleet-" + peer.uuidString.lowercased()) }

    // MARK: Asking the other Macs

    /// The Macs of the fleet and the link to each. None without Fleet.
    func fleetDesignMacs() async -> [FleetDesignMac] {
        await enqueueValue { (self.fleet?.memberLinks() ?? []).map { FleetDesignMac(id: $0.hostID, name: $0.name, link: $0.link) } }
    }

    /// The designs every other Mac of the fleet holds, asked of each at once, and why a Mac's are missing.
    func fleetDesignListing() async -> FleetDesignsListing {
        let macs = await fleetDesignMacs()
        let answers = await withTaskGroup(of: (Int, [FleetDesignSummary], String?).self) { group in
            for (index, mac) in macs.enumerated() {
                group.addTask {
                    guard let link = mac.link else { return (index, [], "\(mac.name) isn't connected now, so its designs aren't listed.") }
                    do {
                        guard case .listing(let designs, _) = try await link.fleetDesign(.list, timeout: Self.fleetDesignReadTimeout) else {
                            return (index, [], "\(mac.name) answered with no designs.")
                        }
                        return (index, designs.map {
                            FleetDesignSummary(id: $0.id, name: $0.name, boardCount: $0.boardCount, system: $0.systemNamespace,
                                               mac: mac.name, macID: mac.id)
                        }, nil)
                    } catch {
                        return (index, [], "\(mac.name)'s designs aren't listed: \(Self.fleetDesignWords(error))")
                    }
                }
            }
            var all: [(Int, [FleetDesignSummary], String?)] = []
            for await answer in group { all.append(answer) }
            return all.sorted { $0.0 < $1.0 }
        }
        let listing = FleetDesignsListing(designs: answers.flatMap(\.1), notes: answers.compactMap(\.2))
        fleetDesignDirectory.record(listing.designs)
        return listing
    }

    /// The Mac of the fleet that holds `designID`, from the last listing, else from a new one. Nil when no Mac does.
    func fleetDesignHolder(_ designID: DesignID) async -> FleetDesignMac? {
        if let id = fleetDesignDirectory.owner(of: designID), let mac = await fleetDesignMacs().first(where: { $0.id == id }) { return mac }
        _ = await fleetDesignListing()
        guard let id = fleetDesignDirectory.owner(of: designID) else { return nil }
        return await fleetDesignMacs().first { $0.id == id }
    }

    /// A read of a design this Mac doesn't hold, asked of `mac`, which does. Throws why it can't.
    func fleetDesignRead(_ request: FleetDesignRequest, on mac: FleetDesignMac) async throws -> FleetDesignResult {
        try await ask(mac, request, timeout: Self.fleetDesignReadTimeout)
    }

    private func ask(_ mac: FleetDesignMac, _ request: FleetDesignRequest, timeout: TimeInterval) async throws -> FleetDesignResult {
        guard let link = mac.link else {
            throw DesignReferenceError("mac_unreachable", "That design is on \(mac.name), which isn't connected now. Try again when it is awake.")
        }
        do {
            return try await link.fleetDesign(request, timeout: timeout)
        } catch {
            let code = if case RemoteHostClientError.rejected(let code, _) = error { code } else { "mac_unreachable" }
            throw DesignReferenceError(code, "That design is on \(mac.name): \(Self.fleetDesignWords(error))")
        }
    }

    static func fleetDesignWords(_ error: Error) -> String {
        switch error {
        case RemoteHostClientError.rejected(_, let message): message
        case let error as LocalizedError: error.errorDescription ?? "\(error)"
        default: "\(error)"
        }
    }

    /// The Mac of the fleet a reference names: the one it names, or for `local` a design this Mac doesn't
    /// hold, the one that does. Nil for this Mac's own design.
    func fleetDesignHolder(of reference: DesignReference) async throws -> FleetDesignMac? {
        switch reference.host {
        case .remote(let id):
            guard let mac = await fleetDesignMacs().first(where: { $0.id == id }) else {
                throw DesignReferenceError("remote_design", "That design is on a Mac that isn't in this Mac's fleet.")
            }
            return mac
        case .local:
            guard !state.designs.contains(where: { $0.id == reference.designID }) else { return nil }
            return await fleetDesignHolder(reference.designID)
        }
    }

    /// Pins a piece of a design another Mac of the fleet holds, as that Mac pins it; named as this Mac names it.
    func pinFleetDesignReference(_ reference: DesignReference, on mac: FleetDesignMac) async throws -> PreparedDesignReference {
        var local = reference
        local.host = .local
        guard case .pinned(let pin) = try await ask(mac, .pin(local), timeout: Self.fleetDesignReadTimeout) else {
            throw DesignReferenceError("design_failed", "\(mac.name) answered with no piece.")
        }
        var prepared = PreparedDesignReference(pin: pin, host: nil)
        prepared.reference.host = reference.host
        return prepared
    }

    /// The copy of a piece of a design another Mac holds, for a send to `agentID`: that Mac resolves and draws it,
    /// this one reads its files over the link and keeps them as its own copy. Nothing is kept if any of it fails.
    func captureFleetDesignReference(_ reference: DesignReference, on mac: FleetDesignMac, for agentID: AgentID,
                                     at now: Double) async throws -> SentDesignReference {
        var local = reference
        local.host = .local
        guard case .referenceCopy(let copyID, var payload, let files) = try await ask(mac, .referenceCopy(local), timeout: Self.fleetDesignCopyTimeout) else {
            throw DesignReferenceError("design_failed", "\(mac.name) answered with no copy.")
        }
        // The other Mac lets its copy go whatever happens here.
        defer { if let link = mac.link { Task { _ = try? await link.fleetDesign(.referenceDone(copyID: copyID)) } } }
        guard files.count <= Self.fleetDesignCopyMaxFiles, files.allSatisfy(DesignReferencePayloadStore.isSegment) else {
            throw DesignReferenceError("design_failed", "\(mac.name)'s copy isn't one this Mac keeps.")
        }
        let id = UUID()
        let payloads = designReferencePayloads
        let folder = try await payloads.create(agentID: agentID, payload: id)
        do {
            for name in files {
                var data = Data()
                while true {
                    guard case .chunk(let piece) = try await ask(mac, .referenceFile(copyID: copyID, name: name, offset: data.count),
                                                                timeout: Self.fleetDesignReadTimeout),
                          piece.offset == data.count, piece.total <= DesignImport.maxFileBytes else {
                        throw DesignReferenceError("design_failed", "\(mac.name)'s copy changed while it was read.")
                    }
                    data.append(piece.data)
                    if data.count >= piece.total || piece.data.isEmpty {
                        guard data.count == piece.total, RemoteDesignService.sha256(data) == piece.sha256 else {
                            throw DesignReferenceError("design_failed", "\(mac.name)'s copy of \(name) didn't arrive whole.")
                        }
                        break
                    }
                }
                try await payloads.write([name: data], agentID: agentID, payload: id)
            }
            // This Mac's copy: its id, its thread, and the reference named as this Mac names that design.
            payload.id = id
            payload.agentID = agentID
            payload.reference = payload.reference.fromHost(mac.id)
            payload.capturedAt = now
            // Every file the manifest names is one this Mac read into the copy's folder.
            let named = payload.files + [payload.source, payload.tokensNote].compactMap { $0 } + (payload.boards ?? []).compactMap(\.source)
            guard named.allSatisfy({ files.contains($0.name) }) else {
                throw DesignReferenceError("design_failed", "\(mac.name)'s copy names a file it didn't send.")
            }
            let record = payload.record(folder: folder)
            try await payloads.save(payload)
            let grant = DesignGrant(designID: payload.reference.designID, board: payload.reference.board?.rawValue,
                                    element: payload.reference.element?.description, label: payload.elementLabel, revision: payload.revision,
                                    boardSHA: payload.boardSHA, grantedAt: now, payload: id, page: payload.reference.page, fleetHost: mac.id)
            return SentDesignReference(payload: payload, record: record, grant: grant)
        } catch {
            await payloads.remove(agentID: agentID, payloads: [id])
            throw error
        }
    }
}
