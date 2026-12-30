import DesignSurfaceKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdApp

@Suite("Pinned thread board explorer")
struct ThreadBoardExplorerTests {
    let path = DesignPath("A.dc.html")!
    let source = "\u{FEFF}<x-dc>Kept</x-dc>\r\n"

    private func fixture() -> (ThreadBoardSnapshot.Pin, DesignReferencePayload, DesignExportFiles) {
        let ref = DesignReference(designID: DesignID(rawValue: "checkout"), board: path, revision: 13)!
        let pin = ThreadBoardSnapshot.Pin(agent: AgentID(), copy: UUID(), reference: ref)
        let payload = DesignReferencePayload(id: pin.copy, agentID: pin.agent, reference: ref, design: "Checkout",
                                             revision: 13, capturedAt: 0, width: 320, height: 180,
                                             boardSHA: FleetHash(of: Data(source.utf8)).hex,
                                             source: .init(name: DesignReferenceFileNames.source(ref), bytes: source.utf8.count))
        let files = DesignExportFiles(index: DesignIndex(title: nil), boards: [path], members: [path], sources: [path: source])
        return (pin, payload, files)
    }

    @Test func acceptsOnlyTheAuthorizedCopy() {
        let (pin, original, files) = fixture()
        func size(_ payload: DesignReferencePayload) -> CGSize? {
            ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true).validatedSize(for: pin)
        }
        #expect(size(original) == CGSize(width: 320, height: 180))
        var changed = original
        changed.agentID = AgentID()
        #expect(size(changed) == nil)
        changed = original
        changed.id = UUID()
        #expect(size(changed) == nil)
        changed = original
        changed.revision += 1
        #expect(size(changed) == nil)
        changed.reference = changed.reference.pinned(at: changed.revision)
        #expect(size(changed) == nil)
        changed = original
        changed.source = nil
        #expect(size(changed) == nil)
        changed = original
        changed.width = .infinity
        #expect(size(changed) == nil)
    }

    @Test func rejectsSubstitutionAndAllowsKeptProposals() {
        var (pin, payload, files) = fixture()
        files.sources[path] = source.replacingOccurrences(of: "Kept", with: "Live")
        #expect(ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true).validatedSize(for: pin) == nil)
        files.sources[path] = source
        payload.boardSHA = nil
        #expect(ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true).validatedSize(for: pin) == nil)
        for kind in [DesignReferencePayload.Proposal.Kind.change, .draft] {
            payload.proposal = .init(kind: kind, baseSHA: "previous")
            #expect(ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true).validatedSize(for: pin) != nil)
        }
    }

    @Test func readerMustAttestTheWholeBundleEvenWhenRootMatches() {
        let (pin, payload, original) = fixture()
        let imported = DesignPath("Part.dc.html")!
        var kept = original
        kept.members.append(imported)
        kept.sources[imported] = "Kept"
        kept.support["theme.css"] = Data("Kept".utf8)
        kept.assets["icon"] = .init(name: "icon.png", data: Data([1]))

        // Simulate the reader's proof with a scratch copy. The explorer must consume
        // the reader's verdict even when the root digest and revision still match.
        func accepted(_ files: DesignExportFiles) -> Bool {
            let proof = files == kept
            return ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: proof).validatedSize(for: pin) != nil
        }
        #expect(accepted(kept))
        #expect(ThreadBoardSnapshot(payload: payload, files: kept, verifiedFiles: false).validatedSize(for: pin) == nil)
        var changed = kept
        changed.sources[imported] = "Live"
        #expect(!accepted(changed))
        changed = kept
        changed.members.removeLast()
        #expect(!accepted(changed))
        changed = kept
        changed.support["theme.css"] = Data("Live".utf8)
        #expect(!accepted(changed))
        changed = kept
        changed.assets["icon"]?.data = Data([2])
        #expect(!accepted(changed))
        changed = kept
        changed.index.title = "Live"
        #expect(!accepted(changed))
    }

    @Test func sameLengthProposalNeedsExactPinnedBytes() {
        let (pin, original, kept) = fixture()
        var payload = original
        payload.boardSHA = nil
        var changed = kept
        changed.sources[path] = source.replacingOccurrences(of: "Kept", with: "Live")
        #expect(changed.sources[path]?.utf8.count == payload.source?.bytes)
        for kind in [DesignReferencePayload.Proposal.Kind.change, .draft] {
            payload.proposal = .init(kind: kind)
            for files in [kept, changed] {
                let proof = files.sources[path].map { $0.utf8.elementsEqual(source.utf8) } == true
                let snapshot = ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: proof)
                #expect((snapshot.validatedSize(for: pin) != nil) == proof)
            }
        }
    }

    @MainActor @Test func onlyTerminationEndsAnOtherwiseUsableBoard() {
        #expect(!ThreadBoardSession.endsSession(.problem(.init(phase: "import", message: "Partial render"))))
        #expect(!ThreadBoardSession.endsSession(.link(path)))
        #expect(ThreadBoardSession.endsSession(.terminated))
        #expect(!ThreadBoardSession.hasCapacity(5))
        #expect(ThreadBoardSession.hasCapacity(4))
    }

    @MainActor @Test func hungReadTimesOutAndRetryIgnoresLateAnswer() async {
        let (pin, payload, files) = fixture()
        let session = ThreadBoardSession()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var reply: CheckedContinuation<ThreadBoardSnapshot?, Never>?
        let first = Task { @MainActor in
            await session.load(pin, timeout: .zero) { _, _ in
                await withCheckedContinuation { continuation in
                    reply = continuation
                    signal.finish()
                }
            }
        }
        for await _ in started {}
        await first.value
        #expect(session.failed)
        await session.load(pin) { _, _ in
            #expect(!session.failed)
            reply?.resume(returning: ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true))
            session.stop()
            return nil
        }
        #expect(session.view == nil)
        #expect(!session.failed)
    }

    @MainActor @Test func teardownIgnoresLateReadAndMissingCopyFallsBack() async {
        let (pin, payload, files) = fixture()
        let session = ThreadBoardSession()
        await session.load(pin) { agent, copy in
            #expect(agent == pin.agent && copy == pin.copy)
            session.stop()
            return ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true)
        }
        #expect(session.view == nil)
        #expect(!session.failed)
        await session.load(pin) { _, _ in nil }
        #expect(session.failed)
        #expect(session.view == nil)
    }

    @MainActor @Test func panStopsAtEdgesAndFitCenters() {
        let size = CGSize(width: 320, height: 180)
        let drag = CGSize(width: -500, height: 500)
        #expect(ThreadBoardSession.offset(.zero, drag: drag, size: size, scale: 2, room: size) == CGSize(width: -160, height: 90))
        #expect(ThreadBoardSession.offset(drag, drag: .zero, size: size, scale: 1, room: size) == .zero)
    }

    @Test func explorableNeedsPinnedBoardCopyAndReader() {
        let ref = DesignReference(designID: DesignID(rawValue: "checkout"), board: path, revision: 13)!
        let read: ThreadBoardSnapshot.Reader = { _, _ in nil }
        var board = DesignReferenceChips.Board(design: "Checkout", board: "A", meta: [], hasPicture: true, reference: ref)
        #expect(!board.isExplorable(with: read))
        board.copy = UUID()
        #expect(board.isExplorable(with: read))
        #expect(!board.isExplorable(with: nil))
        board.reference = ref.unpinned
        #expect(!board.isExplorable(with: read))
        board.reference = DesignReference(designID: ref.designID, revision: 13)!
        #expect(!board.isExplorable(with: read))
    }

    @Test func staleAndPendingBoardsStayExplorable() {
        let ref = DesignReference(designID: DesignID(rawValue: "checkout"), board: path, revision: 13)!
        let read: ThreadBoardSnapshot.Reader = { _, _ in nil }
        var board = DesignReferenceChips.Board(design: "Checkout", board: "A", meta: [], hasPicture: true, reference: ref)
        board.copy = UUID()
        board.showLatest = "Show v15"
        board.boardSHA = "pinned"
        #expect(board.isExplorable(with: read))
        for kind in [DesignReferencePayload.Proposal.Kind.draft, .change] {
            board.proposal = .init(kind: kind, baseSHA: kind == .change ? "previous" : nil)
            #expect(board.isExplorable(with: read))
        }
        board.proposal = .init(kind: .change, state: .added, baseSHA: "previous")
        #expect(board.isExplorable(with: read))
    }

    private func verifiedBundle(agent: AgentID, copy: UUID,
                                proposal: DesignReferencePayload.Proposal? = nil) -> ThreadBoardSnapshot {
        let ref = DesignReference(designID: DesignID(rawValue: "checkout"), board: path, revision: 13)!
        var payload = DesignReferencePayload(id: copy, agentID: agent, reference: ref, design: "Checkout",
                                             revision: 13, capturedAt: 0, width: 320, height: 180,
                                             source: .init(name: DesignReferenceFileNames.source(ref), bytes: source.utf8.count))
        payload.proposal = proposal
        let digest = FleetHash(of: Data(source.utf8)).hex
        if proposal != nil {
            payload.sourceSHA = digest
        } else {
            payload.boardSHA = digest
            payload.sourceSHA = digest
        }
        let files = DesignExportFiles(index: DesignIndex(title: nil, boards: [path: .init(x: 0, y: 0, w: 320, h: 180)], order: [path]),
                                      boards: [path], members: [path], sources: [path: source])
        return ThreadBoardSnapshot(payload: payload, files: files, verifiedFiles: true)
    }

    @MainActor @Test func designShowCopyResolvesToInteractiveSnapshotInOrdinaryAndLeadChats() async {
        // design_show(designID, path) names a kept copy with no prior reference: fresh chips
        // whose only knowledge is what the reader serves. An ordinary chat and a lead chat
        // take the same path, and what comes back draws live: the board's exact source bytes
        // with a size the explorer accepts, not just a PNG.
        let ordinary = AgentID()
        let lead = AgentID()
        let ordinaryCopy = UUID()
        let leadCopy = UUID()
        let ordinaryChips = DesignReferenceChips(agentID: ordinary, io: .init(boardSnapshot: { id in
            id == ordinaryCopy ? verifiedBundle(agent: ordinary, copy: ordinaryCopy) : nil
        }))
        let leadChips = DesignReferenceChips(agentID: lead, io: .init(boardSnapshot: { id in
            id == leadCopy ? verifiedBundle(agent: lead, copy: leadCopy) : nil
        }))
        #expect(ordinaryChips.boards.isEmpty && leadChips.boards.isEmpty)
        for (chips, agent, copy) in [(ordinaryChips, ordinary, ordinaryCopy), (leadChips, lead, leadCopy)] {
            guard let snapshot = await chips.readBoardSnapshot(agentID: agent, copyID: copy) else {
                #expect(Bool(false), "a kept copy resolves")
                continue
            }
            #expect(snapshot.verifiedFiles)
            #expect(snapshot.files.sources[path]?.utf8.elementsEqual(source.utf8) == true)
            let pin = ThreadBoardSnapshot.Pin(agent: agent, copy: copy, reference: snapshot.payload.reference)
            #expect(snapshot.validatedSize(for: pin) == CGSize(width: 320, height: 180))
        }
    }

    @MainActor @Test func snapshotReaderKeepsRevocationAndIsolation() async {
        // Showing grants no new access: another thread's copy, a revoked grant and an
        // unknown copy all answer nil so the explorer draws the picture.
        let agent = AgentID()
        let copy = UUID()
        let chips = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { id in
            id == copy ? verifiedBundle(agent: agent, copy: copy) : nil
        }))
        #expect(await chips.readBoardSnapshot(agentID: agent, copyID: UUID()) == nil)
        #expect(await chips.readBoardSnapshot(agentID: AgentID(), copyID: copy) == nil)
        let revoked = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { _ in nil }))
        #expect(await revoked.readBoardSnapshot(agentID: agent, copyID: copy) == nil)
    }

    @MainActor @Test func pendingDraftResolvesToInteractiveSnapshot() async {
        // A draft carries no boardSHA: its capture hash stands in, and the bundle still
        // draws live while it waits to be added.
        let agent = AgentID()
        let copy = UUID()
        let chips = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { _ in
            verifiedBundle(agent: agent, copy: copy, proposal: .init(kind: .draft))
        }))
        guard let snapshot = await chips.readBoardSnapshot(agentID: agent, copyID: copy) else {
            #expect(Bool(false), "a kept draft resolves")
            return
        }
        #expect(snapshot.payload.boardSHA == nil)
        let pin = ThreadBoardSnapshot.Pin(agent: agent, copy: copy, reference: snapshot.payload.reference)
        #expect(snapshot.validatedSize(for: pin) == CGSize(width: 320, height: 180))
    }
}
