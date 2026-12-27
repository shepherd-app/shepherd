import CryptoKit
import Foundation
import ShepherdCore

/// One worker's return, not a status read from today's board. Body is untrusted prose.
public struct NativeWorkReport: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let work: Int
    public let title: String
    public let status: OrchestratorUpdate.Kind
    public let body: String

    public let threadID: AgentID?
    public let pullRequestNumber: Int?
    /// Non-nil if body is only the tail. Use this original first line for the collapsed preview.
    public let clippedSummary: String?

    public init(id: UUID = UUID(), work: Int, title: String, status: OrchestratorUpdate.Kind, body: String,
                threadID: AgentID?, pullRequestNumber: Int?, clippedSummary: String?) {
        self.id = id
        self.work = work
        self.title = title
        self.status = status
        self.body = body
        self.threadID = threadID
        self.pullRequestNumber = pullRequestNumber
        self.clippedSummary = clippedSummary
    }
}

/// Host-only provenance, carried beside the ordinary prompt. Keep byte ranges rather than
/// doubling large reports in checkpoints, thread-origins and every snapshot. Never look for
/// headers in prose. The digest guards against a changed row reusing a saved entry ID.
public struct NativeWorkReportBatch: Codable, Hashable, Sendable, Identifiable {
    private struct Part: Codable, Hashable, Sendable {
        let id: UUID
        let work: Int
        let title: String
        let status: OrchestratorUpdate.Kind
        let threadID: AgentID?
        let pullRequestNumber: Int?
        let clippedSummary: String?
        let start: Int
        let count: Int
    }

    public let id: UUID
    private let parts: [Part]
    private let digest: Data

    public init(id: UUID = UUID(), prompt: String, reports: [(offset: Int, report: NativeWorkReport)]) {
        self.id = id
        parts = reports.map { offset, report in
            Part(id: report.id, work: report.work, title: report.title, status: report.status,
                 threadID: report.threadID, pullRequestNumber: report.pullRequestNumber, clippedSummary: report.clippedSummary,
                 start: offset, count: report.body.utf8.count)
        }
        digest = Data(SHA256.hash(data: Data(prompt.utf8)))
    }

    public func reports(in prompt: String) -> [NativeWorkReport] {
        let bytes = Data(prompt.utf8)
        guard digest == Data(SHA256.hash(data: bytes)) else { return [] }
        var reports: [NativeWorkReport] = []
        var end = 0
        for part in parts {
            guard part.start >= end, part.start <= bytes.count, part.count >= 0,
                  part.count <= bytes.count - part.start else { return [] }
            end = part.start + part.count
            guard let body = String(data: bytes[part.start..<end], encoding: .utf8) else { return [] }
            reports.append(.init(id: part.id, work: part.work, title: part.title, status: part.status, body: body,
                                 threadID: part.threadID, pullRequestNumber: part.pullRequestNumber, clippedSummary: part.clippedSummary))
        }
        return reports
    }
}

extension NativeThreadMessage {
    /// Empty for human input (even a paste of a whole prompt), other notices and old hosts.
    public var workReports: [NativeWorkReport] {
        guard role == "user", let workReportBatch else { return [] }
        return workReportBatch.reports(in: blocks.filter { $0.kind == .text }.map(\.text).joined())
    }
}
