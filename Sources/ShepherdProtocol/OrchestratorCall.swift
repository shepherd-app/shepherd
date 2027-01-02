import Foundation
import ShepherdCore

/// What an Orchestrator's own thread asks its host (`orchestrator_*`, shepherd-orchestrator.ts), answered with text for the model.
/// The host binds the caller to its connection, so a request never names an Orchestrator.
public enum OrchestratorCall: Codable, Hashable, Sendable {
    /// Everything in brief, or one piece of work with its thread's last message, or one objective in full.
    case status(work: Int?, report: Int? = nil, offset: Int? = nil, objective: Int? = nil)
    /// One page of local worker launch choices, optionally restricted to one harness.
    case models(harness: String? = nil, offset: Int? = nil)
    /// All of it or none. Optional `objective` sets a default objective group for items in the batch.
    case dispatch(work: [Dispatch], callID: String? = nil, objective: Int? = nil)
    case send(work: Int, text: String)
    case finish(work: Int? = nil, objective: Int? = nil, outcome: Outcome, note: String)
    /// Create or update a persistent objective.
    case objective(objective: Int? = nil, title: String? = nil, goal: String? = nil, kind: OrchestratorObjective.Kind? = nil,
                   work: [Int]? = nil, attemptedSteps: [String]? = nil, addStep: String? = nil,
                   blockers: [String]? = nil, nextAction: String? = nil, reopen: Bool? = nil, callID: String? = nil)
    case review(work: Int, head: String, action: OrchestratorReviewMark.Action, evidence: String, proof: OrchestratorReviewMark.Proof? = nil, waitingOn: Int? = nil)
    case setFallbacks(models: [String])

    // The worker can only open an advisory request, not nominate an owner, dialog or answer source.
    case consult(question: String, details: String?, options: [String]?, pictures: [String]?)
    case inbox
    case resolve(work: Int, questionID: UUID, attempt: UUID, advice: String?, escalate: Bool?)

    public enum Outcome: String, Codable, Hashable, Sendable {
        case done, stopped
        case needsYou = "needs_you"
    }

    public struct Dispatch: Codable, Hashable, Sendable {
        public var title: String
        public var brief: String
        public var kind: OrchestratorWork.Kind?
        /// A Space's name or folder; nil is the Orchestrator's own.
        public var project: String?
        public var model: String?
        public var thinking: ThinkingLevel?
        public var speed: ServiceTier?
        /// Another piece's title in the same call, or earlier work as "W3" (`OrchestratorLead.dispatch`).
        public var after: [String]?
        public var host: String?
        public var reviews: Int?
        /// An existing branch or ref to start from instead of the project's base. Never with `after`.
        public var baseBranch: String?
        /// Optional objective number (e.g. 1 for O1) grouping this assignment.
        public var objective: Int?

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(title: c.decode(String.self, forKey: .title), brief: c.decode(String.self, forKey: .brief),
                          kind: c.decodeIfPresent(OrchestratorWork.Kind.self, forKey: .kind),
                          project: c.decodeIfPresent(String.self, forKey: .project), model: c.decodeIfPresent(String.self, forKey: .model),
                          thinking: c.decodeIfPresent(ThinkingLevel.self, forKey: .thinking),
                          speed: c.contains(.speed) ? c.decode(ServiceTier.self, forKey: .speed) : nil,
                          after: c.decodeIfPresent([String].self, forKey: .after), reviews: c.decodeIfPresent(Int.self, forKey: .reviews),
                          host: c.decodeIfPresent(String.self, forKey: .host), baseBranch: c.decodeIfPresent(String.self, forKey: .baseBranch),
                          objective: c.decodeIfPresent(Int.self, forKey: .objective))
        }

        public init(title: String, brief: String, kind: OrchestratorWork.Kind? = nil, project: String? = nil, model: String? = nil,
                    thinking: ThinkingLevel? = nil, speed: ServiceTier? = nil, after: [String]? = nil, reviews: Int? = nil, host: String? = nil, baseBranch: String? = nil, objective: Int? = nil) {
            self.title = title
            self.brief = brief
            self.kind = kind
            self.project = project
            self.model = model
            self.thinking = thinking
            self.speed = speed
            self.after = after
            self.host = host
            self.reviews = reviews
            self.baseBranch = baseBranch
            self.objective = objective
        }
    }
}
