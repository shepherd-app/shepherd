import CryptoKit
import Foundation
import ShepherdProtocol
import ShepherdRemote

extension NativeThreadMessage {
    /// A worker send ID is evidence of delivery only together with its matching receipt.
    mutating func restoreDelivery(operation: UUID?, batch: NativeWorkReportBatch?) {
        if let batch {
            guard role == "user", !batch.reports(in: blocks.filter { $0.kind == .text }.map(\.text).joined()).isEmpty else { return }
        }
        operationID = operation
        workReportBatch = batch
    }
}

/// One receipt per actual worker return, not per input. Independent of the rotating
/// thread-origin cache. Never save the prompt/body or build a session-wide index.
/// Forks copy receipts under their own session ID; a harness switch keeps the ID.
public struct WorkReportArchive: Sendable {
    private struct Receipt: Codable {
        let operationID: UUID
        let batch: NativeWorkReportBatch
    }

    private let directory: URL

    public init(origins: URL, sessionID: String) {
        let key = SHA256.hash(data: Data(sessionID.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = origins.appendingPathComponent("work-reports", isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }

    private func file(_ entryID: String) -> URL {
        // Only host-generated user:<milliseconds>[#repeat] IDs are passed here.
        directory.appendingPathComponent(Data(entryID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_"))
    }

    func record(_ batch: NativeWorkReportBatch, operationID: UUID, entryID: String) throws {
        let data = try JSONEncoder().encode(Receipt(operationID: operationID, batch: batch))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: file(entryID), options: .atomic)
    }

    /// Full projections and previews only (off the server queue). Incremental folds already
    /// carry the recent in-memory origin. No reads per message in ordinary conversations.
    func restore(in rows: inout [NativeThreadMessage]) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let decoder = JSONDecoder()
        for index in rows.indices where rows[index].role == "user" && rows[index].workReportBatch == nil {
            let row = rows[index]
            guard let data = try? Data(contentsOf: file(row.entryID)),
                  let receipt = try? decoder.decode(Receipt.self, from: data),
                  row.operationID == nil || row.operationID == receipt.operationID else { continue }
            rows[index].restoreDelivery(operation: receipt.operationID, batch: receipt.batch)
        }
    }

    /// Called beside the transcript copy, before publishing the fork.
    public func copy(to fork: WorkReportArchive) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.copyItem(at: directory, to: fork.directory)
    }
}

extension ThreadOriginStore {
    func reports(_ sessionID: String) -> WorkReportArchive {
        WorkReportArchive(origins: directory, sessionID: sessionID)
    }

    /// Enqueued before the ordinary origin update. One atomic receipt restores both the
    /// batch and the send ID used to fence a pending checkpoint after a crash.
    func recordReport(_ batch: NativeWorkReportBatch, sessionID: String, entryID: String, operationID: UUID) {
        io.async {
            do { try self.reports(sessionID).record(batch, operationID: operationID, entryID: entryID) }
            catch { ShepherdLog.warning("Worker report receipt could not be saved: \(error.localizedDescription)") }
        }
    }
}
