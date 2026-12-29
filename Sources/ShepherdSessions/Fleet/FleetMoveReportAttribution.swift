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
    private static func matchesSession(_ data: Data, _ sessionID: String) -> Bool {
        guard let newline = data.firstIndex(of: 10),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any] else { return false }
        return header["type"] as? String == "session" && header["id"] as? String == sessionID
    }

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
        guard matchesSession(transcript, sessionID) else { return [] }
        let rows = Dictionary(RPCThreadState.shownHistory(PiSessionFile.branchMessages(transcript)),
                              uniquingKeysWith: { first, _ in first })
        var earned: [FleetReportAttestation] = []
        for entry in origins.loadSession(sessionID: sessionID).entries {
            guard let batch = entry.record.workReportBatch,
                  FleetReportAttestation(entryID: entry.id, batch: batch).isBounded,
                  let message = rows[entry.id], message.role == "user",
                  proves(batch, textOf: message) else { continue }
            earned.append(FleetReportAttestation(entryID: entry.id, batch: batch))
            if earned.count == FleetReportAttestation.limit { break }
        }
        return earned
    }

    /// Keeps the attested entries the installed transcript still proves, as local origin
    /// records with no operation id. Reads and writes only; never starts, acknowledges, or
    /// moves anything. Writes nothing when nothing verifies.
    static func restore(transcript: Data, sessionID: String, attestations: [FleetReportAttestation]?,
                        origins: ThreadOriginStore) {
        guard let attestations, !attestations.isEmpty, matchesSession(transcript, sessionID) else { return }
        let rows = Dictionary(RPCThreadState.shownHistory(PiSessionFile.branchMessages(transcript)),
                              uniquingKeysWith: { first, _ in first })
        var verified: [(id: String, batch: NativeWorkReportBatch)] = []
        for attestation in attestations.prefix(FleetReportAttestation.limit) {
            guard attestation.isBounded,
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
