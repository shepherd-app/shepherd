import Foundation

/// What one lead has seen of how models did on its own work. Evidence is sparse and recent: a bounded list of attempts, each
/// with the words of its task, the model that ran it and whether its result was verified. Nothing here ranks models in
/// general; each lead owns its own value (it is stored with that lead's team, never shared), so no other team's results can
/// leak in. It only orders the models it is offered, as examples for the lead; it never selects or sends one.
public struct OrchestratorLearning: Codable, Hashable, Sendable {
    /// One attempt's outcome. Keyed by attempt, so recording the same attempt again (a replay, a re-check) is one piece of evidence.
    struct Evidence: Codable, Hashable, Sendable {
        var assignment: AssignmentID
        var attempt: AttemptID
        var model: String
        /// The task's distinct significant words, sorted; the task text itself is not kept.
        var words: [String]
        var verified: Bool
    }

    /// Oldest evidence drops first, so the value stays small and recent work outweighs old.
    public static let capacity = 400
    /// After this many newer pieces of evidence, a result counts half as much.
    static let halfLife = 24.0

    var evidence: [Evidence] = []

    public init() {}

    /// Adds an attempt's outcome. The same attempt twice keeps its first model (an attempt runs on one) and takes the latest
    /// verdict, since a change can invalidate a check. A blank model is not evidence.
    public mutating func record(assignment: AssignmentID, attempt: AttemptID, task: String, model: String, verified: Bool) {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return }
        if let index = evidence.firstIndex(where: { $0.attempt == attempt }) {
            evidence[index].verified = verified
            return
        }
        evidence.append(Evidence(assignment: assignment, attempt: attempt, model: model,
                                 words: Self.words(in: task), verified: verified))
        if evidence.count > Self.capacity { evidence.removeFirst(evidence.count - Self.capacity) }
    }

    /// `available` reordered, best first, from recent comparable work (tasks sharing words with `task`). A model with no
    /// comparable evidence sits at the prior, between ones that did well and ones that did not, so an unfamiliar model is
    /// neither buried nor assumed good; the order among equals is the order given. With no comparable evidence at all, the
    /// order given is returned. Models not in `available` never appear.
    public func suggestions(for task: String, available: [String]) -> [String] {
        var seen = Set<String>()
        let candidates = available.filter { seen.insert($0).inserted }
        let wanted = Set(Self.words(in: task))
        guard !wanted.isEmpty, candidates.count > 1 else { return candidates }

        var successes: [String: Double] = [:]
        var failures: [String: Double] = [:]
        let rescues = rescueAttempts()
        for (position, item) in evidence.enumerated() {
            let shared = Double(wanted.intersection(item.words).count)
            guard shared > 0 else { continue }
            // Overlap relative to the smaller task: a short query matched by a long task still counts.
            let similarity = shared / Double(min(wanted.count, item.words.count))
            let age = Double(evidence.count - 1 - position)
            let weight = similarity * pow(0.5, age / Self.halfLife)
            switch (item.verified, rescues[item.attempt]) {
            case (true, nil): successes[item.model, default: 0] += weight
            case (false, nil): failures[item.model, default: 0] += weight
            // A rescue began from another attempt's unfinished work: a different model finishing it is half a success, but
            // it does not take back the first model's failure, and a rescue that fails or only repeats one's own model
            // says little, since the first attempt already counted against that model.
            case (true, .some(let earlier)) where !earlier.contains(item.model): successes[item.model, default: 0] += weight / 2
            case (_, .some): break
            }
        }
        let score = { (model: String) in
            let s = successes[model] ?? 0, f = failures[model] ?? 0
            return (s + 1) / (s + f + 2)
        }
        return candidates.enumerated()
            .sorted { (score($0.element), $1.offset) > (score($1.element), $0.offset) }
            .map(\.element)
    }

    /// For each attempt that came after an unverified attempt on its assignment, the models of those earlier attempts.
    private func rescueAttempts() -> [AttemptID: Set<String>] {
        var unfinished: [AssignmentID: Set<String>] = [:]
        var result: [AttemptID: Set<String>] = [:]
        for item in evidence {
            if let earlier = unfinished[item.assignment] { result[item.attempt] = earlier }
            if !item.verified { unfinished[item.assignment, default: []].insert(item.model) }
        }
        return result
    }

    /// Lowercased words of three or more letters or digits; shorter ones and a few filler words say nothing about the work.
    static func words(in text: String) -> [String] {
        let filler: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "into", "are", "was", "not"]
        let parts = text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
        return Array(Set(parts.filter { $0.count >= 3 && !filler.contains($0) })).sorted()
    }
}

/// One model call as it actually happened: the model the assignment asked for beside the provider and model that answered.
/// Learning credits the answering model, since a fallback or provider change would otherwise credit the wrong one.
public struct OrchestratorModelCall: Codable, Hashable, Sendable {
    public var attempt: AttemptID
    /// The session entry that holds the call; the same entry copied into another session is the same call.
    public var entry: String
    public var requested: String
    /// "provider/model" as the provider reported; nil when it could not be read (e.g. remote evidence unavailable).
    public var actual: String?

    public init(attempt: AttemptID, entry: String, requested: String, actual: String?) {
        self.attempt = attempt; self.entry = entry; self.requested = requested; self.actual = actual
    }
}

/// The calls an owner has seen, linked to attempts, with copies deduplicated.
public struct OrchestratorCallLedger: Codable, Hashable, Sendable {
    public private(set) var calls: [OrchestratorModelCall] = []

    public init() {}

    /// Returns false for a call whose entry is already known, which keeps its first attempt: a forked session repeats its
    /// parent's entries, and those are not the new attempt's calls.
    @discardableResult
    public mutating func record(_ call: OrchestratorModelCall) -> Bool {
        guard !calls.contains(where: { $0.entry == call.entry }) else { return false }
        calls.append(call)
        return true
    }

    /// The one model that answered every call of the attempt, or nil when there were no calls, any answer is unknown, or
    /// several models answered. Such an attempt is not evidence for any model.
    public func model(for attempt: AttemptID) -> String? {
        let actual = calls.filter { $0.attempt == attempt }.map(\.actual)
        guard let first = actual.first, let model = first, actual.allSatisfy({ $0 == model }) else { return nil }
        return model
    }

    /// Calls answered by something other than what was requested.
    public func substitutions(for attempt: AttemptID) -> [OrchestratorModelCall] {
        calls.filter { $0.attempt == attempt && $0.actual != nil && $0.actual != $0.requested }
    }
}
