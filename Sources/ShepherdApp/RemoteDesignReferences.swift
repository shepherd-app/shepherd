import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdSidebar

// Design references in a connected host's thread (`design.references.v1`): the same chips, "Looked
// at…" lines and @ picker as a local thread's, for that host's own designs. In a host's thread a
// reference is named as the host sees it (`local` there), as its own sends and snapshots name it;
// the host pins, keeps and reads each piece, and this Mac draws the pictures from the files the
// host served. A reference to another Mac's design goes as the host's own copy of it when the host holds that design too (the
// fleet's designs are on every Mac of it); any other is refused before it goes.

@MainActor
extension ShepherdViewModel {
    /// A host's ordinary thread's references, while the Design tool is on here and the host takes
    /// references to its designs; nil for a design's own chat and an older host.
    func remoteDesignReferenceChips(for ref: RemoteAgentRef) -> DesignReferenceChips? {
        guard settings.designToolEnabled,
              let connection = remoteHosts.allConnections.first(where: { $0.id == ref.hostID }),
              connection.supportsDesignCapability(RemoteProtocol.designReferencesCapability),
              let agent = connection.state.agents.first(where: { $0.id == ref.agentID }),
              !connection.state.isDesignAgent(agent), agent.designID == nil else { return nil }
        if let chips = remoteReferenceChips[ref] { return chips }
        let chips = DesignReferenceChips(agentID: ref.agentID, io: remoteReferenceIO(ref))
        chips.place = connection.config.name
        remoteReferenceChips[ref] = chips
        return chips
    }

    func remoteReferenceIO(_ ref: RemoteAgentRef) -> DesignReferenceChips.IO {
        let host = ref.hostID
        let agent = ref.agentID
        return DesignReferenceChips.IO(
            payload: { [weak self] id in await self?.remoteKept(host, agent, id).map { ($0.payload, $0.folder) } },
            freshness: { [weak self] id in await self?.remoteKept(host, agent, id)?.freshness ?? .deleted },
            pinnedFreshness: { [weak self] reference in
                guard let self, let library = self.remoteLibrary(host),
                      case .referenceFreshness(let freshness)? = try? await library.request(.referenceFreshness(reference)) else { return .current }
                return freshness
            },
            lookedAt: { [weak self] ref, aspects in
                guard let self, let library = self.remoteLibrary(host),
                      case .referenceLookedAt(let line)? = try? await library.request(.referenceLookedAt(agentID: agent, ref: ref, aspects: Array(aspects)))
                else { return nil }
                return line
            },
            picture: { [weak self] in self?.remoteReferencePicture($0, host: host) },
            catalog: { [weak self] in await self?.remoteMentionCatalog(host) ?? DesignMentionCatalog() },
            rowPicture: { [weak self] in self?.remoteMentionPicture($0, host: host) },
            wantCrop: { [weak self] item, board, tids in
                guard let self, let rendering = self.remoteDesignRendering(host) else { return }
                rendering.wantMentionCrop(item, board: board, tids: tids) { [weak self] in self?.remoteReferencePicturesLanded(host) }
            },
            wantPictures: { [weak self] scope in self?.wantRemoteMentionPictures(scope, host: host) },
            rowVisibility: { [weak self] item, visible, consumer in
                guard item.kind != .element, let self, let rendering = self.remoteDesignRendering(host) else { return }
                let id = item.reference.designID
                if let path = item.reference.board {
                    rendering.boardPictures.demand(id, path, visible: visible, consumer: consumer)
                    if visible { self.wantRemoteMentionPictures(.design(id, name: ""), host: host) }
                } else {
                    rendering.thumbnails.demand(id, visible: visible, consumer: consumer)
                }
            },
            open: { [weak self] reference in
                guard let self else { return }
                let design = RemoteDesignRef(hostID: host, designID: reference.designID)
                self.openRemoteDesign(design)
                if let page = reference.page { self.remoteDesignScreen(design)?.reveal(page: page) }
                else if let board = reference.board { self.remoteDesignScreen(design)?.reveal(board: board, element: reference.element) }
            },
            showBeside: { [weak self] in self?.showBoardBeside(.remote(ref), $0) },
            fullScreen: { [weak self] in self?.showBoardBeside(.remote(ref), $0, fullScreen: true) },
            original: { [weak self] reference, sha in
                guard let self, self.settings.designToolEnabled, let source = self.remoteLibrary(host)?.source(reference.designID),
                      let rendering = self.remoteDesignRendering(host) else { return nil }
                return await rendering.original(reference, sha: sha, source: source)
            },
            settle: { [weak self] id, accept in
                guard let self, let connection = self.remoteHosts.allConnections.first(where: { $0.id == host }),
                      connection.supportsDesignCapability(RemoteProtocol.designBoardsCapability), let library = self.remoteLibrary(host) else {
                    throw DesignReferenceFailure("Update Shepherd on the host to add boards its threads draw.")
                }
                _ = try await library.request(.settleBoardProposal(agentID: agent, payloadID: id, accept: accept))
            },
            attach: { [weak self] reference in try await self?.attachRemoteDesignReference(reference, to: ref) },
            sendLatest: { [weak self] reference in
                do { try await self?.attachRemoteDesignReference(reference.unpinned, to: ref) } catch {
                    self?.remoteActionError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                }
            },
            startDesign: { [weak self] in
                self?.openNewDesign()
                self?.newDesign.choose(host: host)
            },
            boardSnapshot: { [weak self] id in await self?.remoteBoardSnapshot(host, agent, id) })
    }

    private func remoteLibrary(_ host: UUID) -> RemoteDesignLibrary? {
        remoteHosts.allConnections.first { $0.id == host }?.designs
    }

    /// The @ picker, a pasted reference, "Send vN" in a host's thread: the piece pinned by the
    /// host and waiting in the composer, named as the host sees it. A piece of this Mac's or any
    /// other host's design is refused (the host can't read it).
    func attachRemoteDesignReference(_ reference: DesignReference, to ref: RemoteAgentRef) async throws {
        // A reference from this thread (its picker, its chips) is the host's own; one copied from
        // the host's canvas here names the host.
        let mine: DesignReference
        switch reference.host {
        case .local: mine = reference.fromHost(ref.hostID)
        case .remote(let id) where id == ref.hostID: mine = reference
        case .remote:
            // Another Mac's design that the host holds too (the fleet's designs): the host's own copy of it.
            guard let held = remoteHosts.allConnections.first(where: { $0.id == ref.hostID })?.state.designs,
                  let same = Self.sameDesign(reference, in: held, as: .remote(ref.hostID)) else {
                throw DesignReferenceFailure(RemoteHostClient.designReferencesRefusal)
            }
            mine = same
        }
        let prepared = try await prepareDesignReference(mine)
        guard let named = prepared.reference.onHost(ref.hostID) else { throw DesignReferenceFailure(RemoteHostClient.designReferencesRefusal) }
        let attached = NativeAttachedReference(reference: named, label: prepared.reference.label ?? prepared.piece, outline: prepared.outline)
        guard remoteThreadStores.store(for: ref).attach(reference: attached) else {
            throw DesignReferenceFailure("A message carries at most \(DesignReferenceRecord.maxPerMessage) design references.")
        }
        wantRemoteMentionPictures(.design(reference.designID, name: ""), host: ref.hostID)
    }

    // MARK: Reads

    /// What the host kept of a sent piece, read once for a chip's copy and its standing together;
    /// its picture is kept under this Mac's temporary folder for the chip to draw.
    private func remoteKept(_ host: UUID, _ agent: AgentID, _ id: UUID)
        async -> (payload: DesignReferencePayload, folder: URL, freshness: DesignReferenceFreshness)? {
        let key = "\(host)/\(agent.rawValue)/\(id)"
        if let reading = remoteKeptReads[key] { return await reading.value }
        let reading = Task { @MainActor [weak self] () -> (payload: DesignReferencePayload, folder: URL, freshness: DesignReferenceFreshness)? in
            guard let library = self?.remoteLibrary(host),
                  case .referenceKept(let payload, let picture, let freshness)? = try? await library.request(.referenceKept(agentID: agent, payloadID: id))
            else { return nil }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-remote-references/\(host.uuidString)/\(id.uuidString)",
                                                                                    isDirectory: true)
            var bytes = picture
            // One too large for that reply comes in pieces.
            if bytes == nil, payload.picture != nil || payload.boards?.first?.picture != nil {
                bytes = try? await library.referencePicture(agentID: agent, payloadID: id)
            }
            if let bytes, let name = payload.picture?.name ?? payload.boards?.first?.picture?.name,
               name == (name as NSString).lastPathComponent, !name.hasPrefix(".") {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? bytes.write(to: folder.appendingPathComponent(name), options: .atomic)
            }
            return (payload, folder, freshness)
        }
        remoteKeptReads[key] = reading
        let answer = await reading.value
        remoteKeptReads[key] = nil
        return answer
    }

    /// A pinned board's explorer snapshot for the host's thread copy: the kept manifest plus its
    /// root and necessary pinned dependencies. Nil on any revocation, mismatch, oversize,
    /// malformed or older-peer refusal so the explorer draws the picture. `verifiedFiles` is
    /// attested only here, on this success path, after every check below passed.
    private func remoteBoardSnapshot(_ host: UUID, _ agent: AgentID, _ id: UUID) async -> ThreadBoardSnapshot? {
        guard let library = remoteLibrary(host),
              let snapshot = try? await library.referenceBoardSnapshot(agentID: agent, payloadID: id),
              snapshot.payload.agentID == agent, snapshot.payload.id == id,
              Self.validatesBoardSnapshot(snapshot.payload, files: snapshot.files) else { return nil }
        return ThreadBoardSnapshot(payload: snapshot.payload, files: snapshot.files, verifiedFiles: true)
    }

    /// Client-side fail-closed checks for a host's snapshot: authorized copy, exact pinned board,
    /// bounded sizes, path grammar and root proof. The host proves the whole bundle against its
    /// content-addressed pins before serving (dependencies, support, assets and index included);
    /// this side re-proves the root bytes and the bundle's shape and bounds, and the explorer's
    /// `validatedSize` rechecks the root before drawing. Transport itself stays inside the trust
    /// boundary (same-user signed host socket; remote behind a trusted network).
    nonisolated static func validatesBoardSnapshot(_ payload: DesignReferencePayload, files: DesignExportFiles) -> Bool {
        guard payload.reference.kind == .board,
              let root = payload.reference.board,
              let revision = payload.reference.revision, revision == payload.revision,
              files.boards == [root],
              let source = files.sources[root],
              let file = payload.source, file.name == DesignReferenceFileNames.source(payload.reference),
              file.bytes > 0, file.bytes <= DesignImport.maxFileBytes,
              source.utf8.count == file.bytes else { return false }
        // Proposals carry no boardSHA, so they require the source hash recorded at capture;
        // anything else matches the recorded source hash, else the long-standing boardSHA.
        // Length alone proves nothing: same-length substituted bytes fail here.
        let digest = FleetHash(of: Data(source.utf8)).hex
        if payload.proposal != nil {
            guard let expected = payload.sourceSHA, digest == expected else { return false }
        } else {
            guard let expected = payload.sourceSHA ?? payload.boardSHA, digest == expected else { return false }
        }
        guard files.members.contains(root),
              files.members.allSatisfy({ files.sources[$0] != nil }),
              files.index.boards[root] != nil else { return false }
        for (path, bytes) in files.support {
            let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !segments.isEmpty, segments.count <= 16, path != "canvas.json", segments.last != "support.js",
                  segments.allSatisfy(DesignImport.isSegment), bytes.count <= DesignImport.maxFileBytes else { return false }
        }
        for asset in files.assets.values {
            guard DesignBundle.isAssetName(asset.name), asset.data.count <= DesignImport.maxFileBytes else { return false }
        }
        let total = files.sources.values.reduce(0) { $0 + $1.utf8.count } + files.support.values.reduce(0) { $0 + $1.count }
            + files.assets.values.reduce(0) { $0 + $1.data.count }
        guard total <= RemoteProtocol.boardSnapshotMaxBytes else { return false }
        return true
    }

    /// What the @ picker lists from a host (`RemoteDesignLibrary.mentionCatalog`).
    func remoteMentionCatalog(_ host: UUID) async -> DesignMentionCatalog {
        guard let library = remoteLibrary(host) else { return DesignMentionCatalog() }
        if library.listing == nil { await library.refresh() }
        return library.mentionCatalog()
    }

    /// The picker opened a host's design (or its board): its files synced, its rows read from
    /// them, and its boards drawn for their rows.
    func wantRemoteMentionPictures(_ scope: MentionScope, host: UUID) {
        guard let rendering = remoteDesignRendering(host), let library = remoteLibrary(host) else { return }
        rendering.thumbnails.landed = { [weak self] in self?.remoteReferencePicturesLanded(host) }
        rendering.boardPictures.landed = { [weak self] in self?.remoteReferencePicturesLanded(host) }
        let id: DesignID
        switch scope {
        case .designs:
            Task { await loadRemoteDesigns() }
            return
        case .design(let design, _): id = design
        case .board(let reference, _, _): id = reference.designID
        }
        Task {
            let revision = library.mentionsRevision
            await library.openMentions(id)
            if let index = library.source(id).index { rendering.boardPictures.request(id, snapshot: index.snapshot) }
            guard library.mentionsRevision != revision else { return }
            for (ref, chips) in remoteReferenceChips where ref.hostID == host { chips.startCatalogRead() }
        }
    }

    private func remoteReferencePicturesLanded(_ host: UUID) {
        for (ref, chips) in remoteReferenceChips where ref.hostID == host { chips.picturesChanged() }
    }

    private func remoteReferencePicture(_ reference: DesignReference, host: UUID) -> CGImage? {
        remoteDesignRenderings[host]?.referencePicture(reference)
    }

    private func remoteMentionPicture(_ item: DesignMentionItem, host: UUID) -> CGImage? {
        remoteDesignRenderings[host]?.mentionPicture(item)
    }

    /// A host's designs changed: its threads' chips read how they stand again.
    func remoteReferencesDesignsChanged(_ host: UUID) {
        for (ref, chips) in remoteReferenceChips where ref.hostID == host { chips.designsChanged() }
    }
}
