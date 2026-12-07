import Foundation

/// What a Project's threads have spent, read on its owner from each thread's own session record: every call's usage as the
/// provider reported it (the sum pi's `get_session_stats` makes), never an estimate. Explicit reads only (`ProjectRuntimeRequest.usage`);
/// never stored with the Project.
public struct ProjectUsage: Codable, Hashable, Sendable {
    public struct Tokens: Codable, Hashable, Sendable {
        /// Uncached prompt tokens.
        public var input = 0
        public var output = 0
        public var cacheRead = 0
        public var cacheWrite = 0
        /// The provider's price for the calls, in dollars; 0 where the provider reports none.
        public var cost: Double = 0
        public var total: Int { input + output + cacheRead + cacheWrite }

        public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, cost: Double = 0) {
            self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite; self.cost = cost
        }

        public mutating func add(_ other: Tokens) {
            input += other.input; output += other.output; cacheRead += other.cacheRead; cacheWrite += other.cacheWrite; cost += other.cost
        }
    }

    /// One model's part: "provider/model" as pi named it.
    public struct ModelShare: Codable, Hashable, Sendable, Identifiable {
        public var model: String
        public var tokens: Tokens
        public var id: String { model }
        public init(model: String, tokens: Tokens) { self.model = model; self.tokens = tokens }
    }

    /// A helper (native subagent or workflow step) a thread started. Its spend is also in its thread's `tokens`.
    public struct Helper: Codable, Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var tokens: Tokens
        public init(id: String, name: String, tokens: Tokens) { self.id = id; self.name = name; self.tokens = tokens }
    }

    public struct Thread: Codable, Hashable, Sendable, Identifiable {
        public enum Role: String, Codable, Sendable { case coordinator, task }
        public var id: AgentID
        public var role: Role
        public var taskID: ProjectTaskID?
        public var title: String
        public var phase: ProjectTask.Phase?
        /// Resolved and moved out of the Project's working set: counted, but no longer listed with the Project's tasks.
        public var archived: Bool
        /// Its session records are not on this owner (a task run on another Mac): nothing of it is counted.
        public var unavailable: Bool
        /// The thread and its helpers together.
        public var tokens: Tokens
        /// Of `tokens`, what calls in the hour before `ProjectUsage.measuredAt` spent.
        public var lastHour: Tokens
        public var models: [ModelShare]
        public var helpers: [Helper]

        public init(id: AgentID, role: Role, taskID: ProjectTaskID? = nil, title: String, phase: ProjectTask.Phase? = nil,
                    archived: Bool = false, unavailable: Bool = false, tokens: Tokens = .init(), lastHour: Tokens = .init(),
                    models: [ModelShare] = [], helpers: [Helper] = []) {
            self.id = id; self.role = role; self.taskID = taskID; self.title = title; self.phase = phase; self.archived = archived
            self.unavailable = unavailable; self.tokens = tokens; self.lastHour = lastHour; self.models = models; self.helpers = helpers
        }
    }

    /// Milliseconds since the epoch on the owner's clock.
    public var measuredAt: Double
    public var tokens: Tokens
    public var models: [ModelShare]
    /// Largest spend first.
    public var threads: [Thread]

    public init(measuredAt: Double, tokens: Tokens = .init(), models: [ModelShare] = [], threads: [Thread] = []) {
        self.measuredAt = measuredAt; self.tokens = tokens; self.models = models; self.threads = threads
    }

    /// A thread's part of the Project's total, 0...1.
    public func share(_ thread: Thread) -> Double {
        tokens.total > 0 ? Double(thread.tokens.total) / Double(tokens.total) : 0
    }
}
