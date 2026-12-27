import Foundation
import ShepherdCore

/// Host-generated address. A remote owner must additionally authenticate its assignment and
/// compare the live attempt at the destination. Not a bearer token or a native dialog ID.
public struct WorkerConsultation: Codable, Hashable, Sendable {
    public struct Address: Codable, Hashable, Sendable {
        public let work: Int
        public let questionID: UUID
        public let attempt: UUID

        public init(work: Int, questionID: UUID, attempt: UUID) {
            self.work = work
            self.questionID = questionID
            self.attempt = attempt
        }
    }

    /// Presentation only. Both copies use the native human answer path. A worker ID
    /// is local to this host, not a Fleet dispatch or a capability to control a thread.
    public struct Dock: Codable, Hashable, Sendable {
        public enum Surface: String, Codable, Sendable { case workerOverride, leadDecision }
        public let address: Address
        public let leadID: AgentID
        public let workerID: AgentID
        public let workTitle: String
        public let surface: Surface

        public init(address: Address, leadID: AgentID, workerID: AgentID, workTitle: String, surface: Surface) {
            self.address = address
            self.leadID = leadID
            self.workerID = workerID
            self.workTitle = workTitle
            self.surface = surface
        }
    }

    public struct Prompt: Codable, Hashable, Sendable {
        public let question: String
        public let details: String?
        public let options: [String]
        public let pictures: [String]

        public init(question: String, details: String?, options: [String], pictures: [String]) {
            self.question = question
            self.details = details
            self.options = options
            self.pictures = pictures
        }

        public var valid: Bool {
            !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.utf8.count <= 300
                && (details?.utf8.count ?? 0) <= 1600 && options.count <= 6 && Set(options).count == options.count
                && options.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 256 }
                && pictures.count <= options.count && pictures.allSatisfy { $0.utf8.count <= 512 }
        }
    }

    public let address: Address
    public let untrusted: Prompt

    public init(address: Address, untrusted: Prompt) {
        self.address = address
        self.untrusted = untrusted
    }

    /// Only a host receiving a native human answer can produce .person. Never decode
    /// a resolution from model text. Advice is not a grant, even if it says it is.
    public enum Resolution: Sendable, Equatable {
        case advice(AgentID, String)
        case person(String)
        case selection(number: Int, untrustedTitle: String)
        case dismissed
    }
}
