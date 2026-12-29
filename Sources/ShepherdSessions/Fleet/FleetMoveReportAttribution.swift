import Foundation
import ShepherdProtocol

/// Report attribution across a move, presentation only. The transcript carries what was
/// said; the sender's support folder keeps which user messages were threads' reports.
/// The move ships only the transcript, so the sender attaches bounded attestations the
/// receiver re-proves against the transcript it installed before keeping anything.
///
/// An attestation is an entry id plus the batch the sender proved against that entry's
/// text. The receiver saves a local origin record with no operation id, so nothing here
/// acknowledges a send, fences a checkpoint, or moves a live id to another Mac. Anything
/// unverified (an unknown entry, a batch that no longer proves the text, oversized
/// metadata) is dropped, and nothing is written when nothing verifies.
enum FleetMoveReportAttribution {
    /// At most this many entries ride a move; reports are few, and the handoff stays small.
    static let maxAttestations = 16
    /// A history entry id longer than this never matches one history gives.
    static let maxEntryIDLength = 128
    /// A batch proving more prompt text than this is not attached; its rows would not fit a page.
    static let maxBatchPromptBytes = 32 * 1024

    /// What a move's read carries, off the queue: nil when the transcript or the origins
    /// are missing, and when the transcript earns nothing. Never the origins themselves.
    static func source(transcript: URL?, origins: URL?, sessionID: String) -> [FleetReportAttestation]? {
        guard let transcript, let origins,
              let data = try? Data(contentsOf: transcript) else { return nil }
        let earned = attestations(transcript: data, sessionID: sessionID, origins: ThreadOriginStore(directory: origins))
        return earned.isEmpty ? nil : earned
    }

    /// The attestations the source transcript earns: one per origin record whose batch the
    /// transcript's own text still proves, keyed by the entry id the receiver will number it.
    /// Only user rows earn attribution; anything else the origins name is left behind.
    static func attestations(transcript: Data, sessionID: String, origins: ThreadOriginStore) -> [FleetReportAttestation] {
        let rows = Dictionary(RPCThreadState.shownHistory(PiSessionFile.branchMessages(transcript)),
                              uniquingKeysWith: { first, _ in first })
        var earned: [FleetReportAttestation] = []
        for entry in origins.loadSession(sessionID: sessionID).entries {
            guard let batch = entry.record.workReportBatch,
                  entry.id.count <= maxEntryIDLength,
                  let encoded = try? JSONEncoder().encode(batch), encoded.count <= maxBatchPromptBytes,
                  let message = rows[entry.id], message.role == "user",
                  proves(batch, textOf: message) else { continue }
            earned.append(FleetReportAttestation(entryID: entry.id, batch: batch))
            if earned.count == maxAttestations { break }
        }
        return earned
    }

    /// Keeps the attested entries the installed transcript still proves, as local origin
    /// records with no operation id. Reads and writes only; never starts, acknowledges, or
    /// moves anything. Writes nothing when nothing verifies.
    static func restore(transcript: Data, sessionID: String, attestations: [FleetReportAttestation]?,
                        origins: ThreadOriginStore) {
        guard let attestations, !attestations.isEmpty, !transcript.isEmpty else { return }
        let rows = Dictionary(RPCThreadState.shownHistory(PiSessionFile.branchMessages(transcript)),
                              uniquingKeysWith: { first, _ in first })
        var verified: [(id: String, batch: NativeWorkReportBatch)] = []
        for attestation in attestations.prefix(maxAttestations) {
            guard attestation.entryID.count <= maxEntryIDLength,
                  let encoded = try? JSONEncoder().encode(attestation.batch), encoded.count <= maxBatchPromptBytes,
                  let message = rows[attestation.entryID], message.role == "user",
                  proves(attestation.batch, textOf: message) else { continue }
            verified.append((attestation.entryID, attestation.batch))
        }
        guard !verified.isEmpty else { return }
        let generation = origins.loadSession(sessionID: sessionID).generation
        for kept in verified {
            let batch = kept.batch
            origins.update(sessionID: sessionID, change: .origin(id: kept.id, edit: { $0.workReportBatch = batch }),
                           generation: generation, receive: { _ in })
        }
    }

    /// Whether `batch` proves `message`'s text the way delivery proof does: the whole
    /// blocks, exactly, so a pasted copy of a report elsewhere never matches by text alone.
    private static func proves(_ batch: NativeWorkReportBatch, textOf message: RPCMessage) -> Bool {
        !batch.reports(in: message.texts.joined()).isEmpty
    }
}
