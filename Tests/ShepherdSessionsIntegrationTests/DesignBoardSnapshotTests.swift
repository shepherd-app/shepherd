import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// The explorer's authorized snapshot against a real server: the kept copy plus its root and
/// pinned dependencies at the exact revision, or nil. Proof failures (substituted root or
/// dependency bytes, same-length altered proposals, tampered composition, missing proof,
/// revocation, cross-thread reads) all fail closed to the picture.
@Suite("Board snapshot proof", .integrationTimeLimit)
struct DesignBoardSnapshotTests {
    static let board = DesignPath("A.dc.html")!
    static let part = DesignPath("Part.dc.html")!
    static let card = #"<div data-el="Checkout funnel" style="width: 390px; height: 844px;"><h2>Checkout funnel</h2><dc-import name="Part"></dc-import></div>"#
    static let piece = #"<div>Part</div>"#

    private func design(_ h: ScratchServer, supportBytes: Int = 0) async throws -> DesignID {
        let id = DesignID()
        _ = try await h.server.createDesign(Design(id: id, name: "Checkout", agentID: nil, createdAt: 1_000))
        _ = try await h.server.writeDesignBoard(id, path: Self.board, source: DesignTests.board(root: Self.card))
        _ = try await h.server.writeDesignBoard(id, path: Self.part, source: DesignTests.board(root: Self.piece))
        _ = try await h.server.updateDesignIndex(id, patch: .object(["boards": .object([
            Self.board.rawValue: .object(["x": .number(0), "y": .number(0), "w": .number(390), "h": .number(844)]),
            Self.part.rawValue: .object(["x": .number(470), "y": .number(0), "w": .number(200), "h": .number(100)]),
        ])]))
        if supportBytes > 0 {
            let folder = try #require(h.server.designs.projectFolder(for: id))
            try Data(repeating: 0x41, count: supportBytes).write(to: folder.appendingPathComponent("notes.css"))
        }
        return id
    }

    private func show(_ h: ScratchServer, _ pi: PiAgent, _ design: DesignID) async throws -> UUID {
        let answer = try await h.server.showDesignBoard(agentID: pi.agent.id, designID: design, path: Self.board, source: nil, title: nil)
        return try #require(answer.lookedAt?.payload)
    }

    private func drawing(_ h: ScratchServer) {
        h.server.onDesignReferenceCapture = { request, respond in
            var captured = DesignReferenceCaptured(boards: [])
            do {
                for board in request.boards {
                    let picture = Data("PNG".utf8)
                    let page = Data("<html></html>".utf8)
                    try picture.write(to: request.folder.appendingPathComponent(board.picture))
                    try page.write(to: request.folder.appendingPathComponent(board.html))
                    captured.boards.append(.init(picture: .init(name: board.picture, bytes: picture.count),
                                                 html: .init(name: board.html, bytes: page.count)))
                }
                respond(.success(captured))
            } catch {
                respond(.failure(DesignReferenceError("render_failed", "\(error)")))
            }
        }
    }

    private func sendBoard(_ h: ScratchServer, _ pi: PiAgent, _ design: DesignID) async throws -> UUID {
        let ready = try await pi.ready()
        let ref = DesignReference(designID: design, board: Self.board)!
        let result = try await pi.request(.send(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                operationID: UUID(), text: "with ref", delivery: .followUp,
                                                designReferences: [DesignReferenceRecord(ref)]))
        guard case .accepted = result else { Issue.record("send refused: \(result)"); throw DesignReferenceError("refused", "send refused") }
        _ = try await pi.snapshot("settle") { !$0.running }
        let grants = h.server.state.agents.first { $0.id == pi.agent.id }?.designGrants ?? []
        return try #require(grants.last?.payload)
    }

    private func keptSource(_ h: ScratchServer, _ agent: AgentID, _ copy: UUID) async throws -> (folder: URL, name: String, bytes: Data) {
        let kept = try #require(await h.server.designReferencePayload(agentID: agent, payloadID: copy))
        let name = try #require(kept.payload.source?.name)
        let data = try #require(await h.server.designReferencePayloads.read(agentID: agent, payload: copy, file: name))
        return (kept.folder, name, data)
    }

    /// Flips one byte of the render object holding `board`'s source at `revision`, without
    /// renaming it, so its content hash no longer matches: a substituted dependency.
    private func corruptPinnedBoard(_ h: ScratchServer, _ design: DesignID, board: DesignPath, revision: UInt64) throws -> Bool {
        guard let pins = h.server.designs.folder(for: design)?.appendingPathComponent("pins", isDirectory: true),
              let indexData = try? Data(contentsOf: pins.appendingPathComponent("index.json")),
              let index = try? JSONSerialization.jsonObject(with: indexData) as? [String: Any],
              let renders = index["renders"] as? [String: [String: Any]],
              let project = renders["\(revision)"]?["project"] as? [String: String],
              let name = project[board.rawValue] else { return false }
        let url = pins.appendingPathComponent(name)
        var data = try Data(contentsOf: url)
        guard !data.isEmpty else { return false }
        data[data.startIndex] ^= 0xFF
        try data.write(to: url, options: .atomic)
        return true
    }

    @Test func regularRoundtripServesPinnedBundleWithProof() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        let snap = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy))
        #expect(snap.payload.sourceSHA != nil && snap.payload.renderSHA != nil)
        #expect(snap.files.boards == [Self.board])
        #expect(snap.files.members.contains(Self.part), "the imported board travels as a pinned dependency")
        #expect(snap.files.sources[Self.board] == DesignTests.board(root: Self.card))
        #expect(snap.files.sources[Self.part] == DesignTests.board(root: Self.piece))
    }

    @Test func staleDesignStillServesThePinnedRevision() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        let newer = DesignTests.board(root: Self.card.replacingOccurrences(of: "Checkout", with: "Changed"))
        _ = try await h.server.writeDesignBoard(design, path: Self.board, source: newer)
        let snap = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy))
        #expect(snap.files.sources[Self.board] == DesignTests.board(root: Self.card))
    }

    @Test func sameLengthRootSubstitutionFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        let (folder, name, bytes) = try await keptSource(h, pi.agent.id, copy)
        var altered = bytes
        altered[altered.startIndex] ^= 0xFF
        #expect(altered.count == bytes.count)
        try altered.write(to: folder.appendingPathComponent(name), options: .atomic)
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy) == nil)
    }

    @Test func dependencyPinCorruptionFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        let before = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy))
        #expect(before.files.members.contains(Self.part))
        #expect(try corruptPinnedBoard(h, design, board: Self.part, revision: before.payload.revision),
                "the dependency's pin object to corrupt")
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy) == nil)
    }

    @Test func tamperedCompositionFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        var payload = try #require(await h.server.designReferencePayloads.load(agentID: pi.agent.id, payload: copy))
        #expect(payload.renderSHA != nil)
        payload.renderSHA = String(repeating: "0", count: 64)
        try await h.server.designReferencePayloads.save(payload)
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy) == nil)
    }

    @Test func crossThreadAndRevokedReadsFail() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await sendBoard(h, pi, design)
        let other = try await PiAgent.launch(on: h)
        #expect(await h.server.designBoardSnapshot(agentID: other.agent.id, payloadID: copy) == nil)
        await h.server.withdrawDesignReferences([copy], from: pi.agent.id)
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy) == nil)
    }

    @Test func proposalsRoundtripAndSameLengthAlterationFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        _ = try await sendBoard(h, pi, design)
        let ref = DesignReference(designID: design, board: Self.board)!

        let sized = #"<script src="./support.js"></script><x-dc><script type="text/x-dc" data-dc-script data-props='{"$preview":{"width":320,"height":480}}'></script><div>Draft</div></x-dc>"#
        let draft = try await h.server.proposeDesignBoard(agentID: pi.agent.id, reference: ref.string, source: sized, title: "B Pay")
        let draftID = try #require(draft.lookedAt?.payload)
        let draftSnap = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: draftID))
        #expect(draftSnap.payload.sourceSHA != nil && draftSnap.payload.renderSHA != nil)
        #expect(draftSnap.files.boards.count == 1 && draftSnap.files.sources[draftSnap.files.boards[0]] == sized)

        let changeSource = DesignTests.board(root: Self.card.replacingOccurrences(of: "Checkout", with: "Changed"))
        let change = try await h.server.proposeDesignBoard(agentID: pi.agent.id, reference: ref.string, source: changeSource, title: nil)
        let changeID = try #require(change.lookedAt?.payload)
        let changeSnap = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: changeID))
        #expect(changeSnap.files.sources[Self.board] == changeSource)

        for id in [draftID, changeID] {
            let (folder, name, bytes) = try await keptSource(h, pi.agent.id, id)
            var altered = bytes
            altered[altered.startIndex] ^= 0xFF
            #expect(altered.count == bytes.count)
            try altered.write(to: folder.appendingPathComponent(name), options: .atomic)
            #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: id) == nil,
                    "same-length altered proposal bytes never authorize")
        }
    }

    @Test func proposalWithoutRecordedProofFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        _ = try await sendBoard(h, pi, design)
        let ref = DesignReference(designID: design, board: Self.board)!
        let changeSource = DesignTests.board(root: Self.card.replacingOccurrences(of: "Checkout", with: "Changed"))
        let change = try await h.server.proposeDesignBoard(agentID: pi.agent.id, reference: ref.string, source: changeSource, title: nil)
        let id = try #require(change.lookedAt?.payload)
        var payload = try #require(await h.server.designReferencePayloads.load(agentID: pi.agent.id, payload: id))
        payload.sourceSHA = nil
        try await h.server.designReferencePayloads.save(payload)
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: id) == nil)
    }

    @Test func shownCopyWithoutGrantServesAndGrantsNothing() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await show(h, pi, design)
        #expect(h.server.state.agents.first { $0.id == pi.agent.id }?.designGrants.isEmpty == true, "a card never adds a grant")
        let snap = try #require(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy))
        #expect(snap.payload.shown == true)
        #expect(snap.files.sources[Self.board] == DesignTests.board(root: Self.card))
        #expect(h.server.state.agents.first { $0.id == pi.agent.id }?.designGrants.isEmpty == true, "reading issues no grant either")
    }

    @Test func shownAccessRequiresOrdinaryDesignUse() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let state = h.server.state
        let me = try #require(state.agents.first { $0.id == pi.agent.id })
        #expect(SessionServer.allowsOrdinaryDesignToolUse(me, in: state), "ordinary and lead chats pass")
        var owned = me
        owned.designID = design
        #expect(!SessionServer.allowsOrdinaryDesignToolUse(owned, in: state), "a design's agent fails")
        var coordinated = me
        coordinated.coordinatorFor = ProjectID()
        #expect(!SessionServer.allowsOrdinaryDesignToolUse(coordinated, in: state), "a coordinator fails")
        var watched = me
        watched.automationOrigin = AutomationOrigin(automationID: AutomationID())
        var withWatched = state
        withWatched.agents.append(watched)
        #expect(!SessionServer.allowsOrdinaryDesignToolUse(watched, in: withWatched), "an automation fails")
    }

    @Test func foreignReferenceFails() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h)
        let copy = try await show(h, pi, design)
        var payload = try #require(await h.server.designReferencePayloads.load(agentID: pi.agent.id, payload: copy))
        let remote = try #require(DesignReference(host: .remote(UUID()), designID: design, board: Self.board, revision: payload.revision))
        payload.reference = remote
        try await h.server.designReferencePayloads.save(payload)
        #expect(await h.server.designBoardSnapshot(agentID: pi.agent.id, payloadID: copy) == nil)
    }

    @Test func chunkedSnapshotRoundtripBelowFrameLimits() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h, supportBytes: 1_100_000)
        let copy = try await show(h, pi, design)
        let service = RemoteDesignService(server: h.server)
        guard case .referenceBoardSnapshot(let payload, files: let inline) =
                try await service.answer(.referenceBoardSnapshot(agentID: pi.agent.id, payloadID: copy)) else {
            Issue.record("wrong result"); return
        }
        #expect(inline == nil, "encoded files past one chunk budget defer to pieces")
        var wire = Data()
        var expected: (sha: String, total: Int)?
        var frames = 0
        repeat {
            let result = try await service.answer(.referenceBoardSnapshotChunk(agentID: pi.agent.id, payloadID: copy, offset: wire.count))
            guard case .chunk(let piece) = result else { Issue.record("wrong piece"); return }
            #expect(piece.offset == wire.count)
            #expect(expected.map { $0 == (piece.sha256, piece.total) } ?? true)
            expected = (piece.sha256, piece.total)
            let frame = try NDJSON.encode(RemoteReply.design(id: 1, result: result))
            #expect(frame.count - 1 <= NDJSON.maxPayloadBytes, "every real frame fits the remote frame")
            frames += frame.count - 1
            wire.append(piece.data)
        } while wire.count < expected!.total
        #expect(frames > NDJSON.maxPayloadBytes, "the frames total past 1 MiB without moving any limit")
        #expect(FleetSyncProtocol.hash(wire) == expected?.sha)
        let files = try BoardSnapshotWire.decode(wire)
        #expect(files.boards == [Self.board])
        #expect(files.support["notes.css"]?.count == 1_100_000)
        guard case .referenceKept(let fresh, _, _) = try await service.answer(.referenceKept(agentID: pi.agent.id, payloadID: copy)) else {
            Issue.record("wrong recheck"); return
        }
        #expect(fresh.id == payload.id && fresh.sourceSHA == payload.sourceSHA)
    }

    @Test func revocationBetweenChunksAborts() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h, supportBytes: 300_000)
        let copy = try await sendBoard(h, pi, design)
        let service = RemoteDesignService(server: h.server)
        guard case .chunk(let first) = try await service.answer(.referenceBoardSnapshotChunk(agentID: pi.agent.id, payloadID: copy, offset: 0)) else {
            Issue.record("wrong piece"); return
        }
        #expect(first.total > RemoteProtocol.designChunkBytes)
        await h.server.withdrawDesignReferences([copy], from: pi.agent.id)
        await #expect(throws: (any Error).self) {
            try await service.answer(.referenceBoardSnapshotChunk(agentID: pi.agent.id, payloadID: copy, offset: first.data.count))
        }
    }

    @Test func tamperBetweenChunksAborts() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        drawing(h)
        let pi = try await PiAgent.launch(on: h)
        let design = try await design(h, supportBytes: 300_000)
        let copy = try await show(h, pi, design)
        let service = RemoteDesignService(server: h.server)
        guard case .chunk(let first) = try await service.answer(.referenceBoardSnapshotChunk(agentID: pi.agent.id, payloadID: copy, offset: 0)) else {
            Issue.record("wrong piece"); return
        }
        let (folder, name, bytes) = try await keptSource(h, pi.agent.id, copy)
        var altered = bytes
        altered[altered.startIndex] ^= 0xFF
        try altered.write(to: folder.appendingPathComponent(name), options: .atomic)
        await #expect(throws: (any Error).self) {
            try await service.answer(.referenceBoardSnapshotChunk(agentID: pi.agent.id, payloadID: copy, offset: first.data.count))
        }
    }
}
