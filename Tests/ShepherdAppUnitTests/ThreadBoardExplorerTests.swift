import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdApp

@Suite("Pinned thread board explorer")
struct ThreadBoardExplorerTests {
    let path = DesignPath("A.dc.html")!
    let source = "<x-dc>Kept</x-dc>"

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
            ThreadBoardSnapshot(payload: payload, files: files).validatedSize(for: pin)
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
        #expect(ThreadBoardSnapshot(payload: payload, files: files).validatedSize(for: pin) == nil)
        files.sources[path] = source
        payload.boardSHA = nil
        #expect(ThreadBoardSnapshot(payload: payload, files: files).validatedSize(for: pin) == nil)
        for kind in [DesignReferencePayload.Proposal.Kind.change, .draft] {
            payload.proposal = .init(kind: kind, baseSHA: "previous")
            #expect(ThreadBoardSnapshot(payload: payload, files: files).validatedSize(for: pin) != nil)
        }
    }

    @MainActor @Test func teardownIgnoresLateReadAndMissingCopyFallsBack() async {
        let (pin, payload, files) = fixture()
        let session = ThreadBoardSession()
        await session.load(pin) { agent, copy in
            #expect(agent == pin.agent && copy == pin.copy)
            session.stop()
            return ThreadBoardSnapshot(payload: payload, files: files)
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
}
