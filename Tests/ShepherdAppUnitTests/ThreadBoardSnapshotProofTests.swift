import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdApp

/// The reader's client-side proof: the root bytes match the recorded digest (proposals require
/// their capture hash; length alone never authorizes), the bundle's shape and bounds hold, and
/// `readBoardSnapshot` rechecks before use. Mirrors the host's own checks; the explorer rechecks
/// the root once more before drawing.
@Suite("Board snapshot client proof")
struct ThreadBoardSnapshotProofTests {
    let path = DesignPath("A.dc.html")!
    let source = "\u{FEFF}<x-dc>Kept</x-dc>\r\n"

    private func payload(copy: UUID = UUID(), agent: AgentID = AgentID(),
                         proposal: DesignReferencePayload.Proposal? = nil) -> DesignReferencePayload {
        let ref = DesignReference(designID: DesignID(rawValue: "checkout"), board: path, revision: 13)!
        var payload = DesignReferencePayload(id: copy, agentID: agent, reference: ref, design: "Checkout",
                                             revision: 13, capturedAt: 0, width: 320, height: 180,
                                             source: .init(name: DesignReferenceFileNames.source(ref), bytes: source.utf8.count))
        payload.proposal = proposal
        if proposal != nil {
            payload.sourceSHA = FleetHash(of: Data(source.utf8)).hex
        } else {
            payload.boardSHA = FleetHash(of: Data(source.utf8)).hex
        }
        return payload
    }

    private func files(source: String? = nil) -> DesignExportFiles {
        let text = source ?? self.source
        return DesignExportFiles(index: DesignIndex(title: nil, boards: [path: .init(x: 0, y: 0, w: 320, h: 180)], order: [path]),
                                 boards: [path], members: [path], sources: [path: text])
    }

    @Test func validBundlesPass() {
        #expect(ShepherdViewModel.validatesBoardSnapshot(payload(), files: files()))
        for kind in [DesignReferencePayload.Proposal.Kind.change, .draft] {
            #expect(ShepherdViewModel.validatesBoardSnapshot(payload(proposal: .init(kind: kind)), files: files()))
        }
    }

    @Test func sameLengthSubstitutionFails() {
        let live = source.replacingOccurrences(of: "Kept", with: "Live")
        #expect(live.utf8.count == source.utf8.count)
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload(), files: files(source: live)))
        for kind in [DesignReferencePayload.Proposal.Kind.change, .draft] {
            #expect(!ShepherdViewModel.validatesBoardSnapshot(payload(proposal: .init(kind: kind)), files: files(source: live)))
        }
    }

    @Test func proposalsRequireRecordedProof() {
        var missing = payload(proposal: .init(kind: .draft))
        missing.sourceSHA = nil
        #expect(!ShepherdViewModel.validatesBoardSnapshot(missing, files: files()))
        // A boardSHA smuggled onto a proposal does not stand in for its capture hash.
        missing.boardSHA = FleetHash(of: Data(source.utf8)).hex
        #expect(!ShepherdViewModel.validatesBoardSnapshot(missing, files: files()))
        var regular = payload()
        regular.sourceSHA = nil
        regular.boardSHA = nil
        #expect(!ShepherdViewModel.validatesBoardSnapshot(regular, files: files()))
    }

    @Test func malformedShapeAndBoundsFail() {
        let payload = payload()
        var wrongBoards = files()
        wrongBoards.boards = []
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload, files: wrongBoards))
        var missingMember = files()
        missingMember.members = []
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload, files: missingMember))
        var badSupport = files()
        badSupport.support["../escape.css"] = Data("x".utf8)
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload, files: badSupport))
        var badAsset = files()
        badAsset.assets["x"] = .init(name: "../evil.png", data: Data("x".utf8))
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload, files: badAsset))
        var huge = files()
        huge.support["big.css"] = Data(repeating: 0x41, count: 5 * 1024 * 1024)
        #expect(!ShepherdViewModel.validatesBoardSnapshot(payload, files: huge))
    }

    @MainActor @Test func readRechecksThreadCopyAndBundleBeforeUse() async {
        let agent = AgentID()
        let copy = UUID()
        let payload = payload(copy: copy, agent: agent)
        let good = ThreadBoardSnapshot(payload: payload, files: files(), verifiedFiles: true)
        let chips = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { _ in good }))
        #expect(await chips.readBoardSnapshot(agentID: agent, copyID: copy)?.payload.id == copy)
        #expect(await chips.readBoardSnapshot(agentID: AgentID(), copyID: copy) == nil)
        #expect(await chips.readBoardSnapshot(agentID: agent, copyID: UUID()) == nil)

        let unattested = ThreadBoardSnapshot(payload: payload, files: files(), verifiedFiles: false)
        let shy = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { _ in unattested }))
        #expect(await shy.readBoardSnapshot(agentID: agent, copyID: copy) == nil)

        var tampered = payload
        tampered.revision += 1
        let swapped = ThreadBoardSnapshot(payload: tampered, files: files(), verifiedFiles: true)
        let lax = DesignReferenceChips(agentID: agent, io: .init(boardSnapshot: { _ in swapped }))
        #expect(await lax.readBoardSnapshot(agentID: agent, copyID: copy) == nil)
    }
}
