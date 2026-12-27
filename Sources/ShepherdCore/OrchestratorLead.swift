import Foundation

/// An Orchestrator: an ordinary thread that dispatches work to other ordinary threads and lands what they make. This is what
/// its thread carries (`Agent.orchestrator`), kept in state.json and sent to every client with the rest of the state, so the
/// work list outlives the threads that did the work. Pure values: the host's `OrchestratorDesk` starts, watches and closes threads.
public struct OrchestratorLead: Codable, Hashable, Sendable {
    /// The person stopped it: nothing starts and nothing wakes the lead until they write to it again or resume it.
    public var stopped = false
    /// Oldest first. Settled work past `settledLimit` is dropped, oldest first.
    public var work: [OrchestratorWork] = []
    /// Models the person said work may move to when a provider's limit is reached, in order.
    public var fallbackModels: [String] = []
    /// What the lead hasn't been told yet. Persisted, so a restart loses none.
    public var updates: [OrchestratorUpdate] = []
    private var nextNumber = 1
    /// The host archives committed batches before replacing this inline tail. The
    /// witness lets it distinguish a new lead from missing or rolled-back storage.
    package var dispatchReceipts: [String: Range<Int>]?
    package var dispatchWitness: String?

    package static func receiptKey(_ id: String) -> String {
        FleetHash(of: Data(id.precomposedStringWithCanonicalMapping.utf8)).hex
    }

    public static let settledLimit = 60
    /// Reviews of one piece of work before it ships with its gaps written down, or goes to the person.
    public static let reviewLimit = 2

    public init() {}

    private enum CodingKeys: String, CodingKey { case stopped, work, fallbackModels, updates, nextNumber, dispatchReceipts, dispatchWitness }
    private enum LegacyKeys: String, CodingKey { case dispatchCalls }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stopped = try c.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
        work = try c.decodeIfPresent([OrchestratorWork].self, forKey: .work) ?? []
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels) ?? []
        updates = try c.decodeIfPresent([OrchestratorUpdate].self, forKey: .updates) ?? []
        dispatchWitness = try c.decodeIfPresent(String.self, forKey: .dispatchWitness)
        if let dispatchWitness, FleetHash(hex: dispatchWitness) == nil {
            throw DecodingError.dataCorruptedError(forKey: .dispatchWitness, in: c, debugDescription: "Invalid receipt witness")
        }
        dispatchReceipts = try c.decodeIfPresent([String: Range<Int>].self, forKey: .dispatchReceipts)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if let calls = try legacy.decodeIfPresent([String: [Int]].self, forKey: .dispatchCalls) {
            if dispatchReceipts == nil { dispatchReceipts = [:] }
            for (id, numbers) in calls {
                let first = numbers.first ?? 1
                guard first > 0, first <= Int.max - numbers.count,
                      numbers.elementsEqual(first..<(first + numbers.count)) else {
                    throw DecodingError.dataCorruptedError(forKey: .dispatchCalls, in: legacy, debugDescription: "Invalid dispatch batch")
                }
                dispatchReceipts?[Self.receiptKey(id)] = first..<(first + numbers.count)
            }
        }
        let saved = try c.decodeIfPresent(Int.self, forKey: .nextNumber)
        let highest = work.map(\.id).max() ?? 0
        guard highest < Int.max - 1, saved != Int.max, dispatchWitness == nil || saved != nil else {
            throw DecodingError.dataCorruptedError(forKey: .nextNumber, in: c, debugDescription: "Invalid work number")
        }
        nextNumber = max(saved ?? 1, highest + 1)
        for (key, range) in dispatchReceipts ?? [:] {
            guard FleetHash(hex: key) != nil, Self.validBatch(range), saved == nil || range.upperBound <= nextNumber else {
                throw DecodingError.dataCorruptedError(forKey: .dispatchReceipts, in: c, debugDescription: "Invalid dispatch receipt")
            }
            nextNumber = max(nextNumber, range.upperBound)
        }
    }

    /// A single call, never a lifetime limit. Check bounds before subtraction or expansion.
    package static func validBatch(_ range: Range<Int>) -> Bool {
        range.lowerBound > 0 && range.upperBound > range.lowerBound && range.upperBound < Int.max
            && range.upperBound - range.lowerBound <= 65_536
    }

    public subscript(_ id: Int) -> OrchestratorWork? { work.first { $0.id == id } }

    public func work(of thread: AgentID) -> OrchestratorWork? { work.first { $0.threadID == thread } }

    /// Working threads and ones waiting for a turn: what Stop acts on.
    public var isBusy: Bool { work.contains { [.waiting, .working].contains($0.state) } }

    // MARK: The lead's calls

    /// Adds everything one call asks for, or nothing. `after` names a piece by its title in this call, or earlier work as "W3". A bare
    /// number is refused: a model counts it from the start of its own list, where W1 is something long finished.
    public mutating func dispatch(_ asked: [(work: OrchestratorWork.Draft, after: [String])], callID: String? = nil, at now: Date) throws(OrchestratorRefusal) -> [Int] {
        if let callID, dispatchWitness != nil, dispatchReceipts?[Self.receiptKey(callID)] == nil {
            throw OrchestratorRefusal("Check the host's dispatch history before starting this work.")
        }
        return try dispatchAfterLookup(asked, callID: callID, at: now)
    }

    /// Only the host can distinguish an archived replay from a fresh call on a cache miss.
    package mutating func dispatchAfterLookup(_ asked: [(work: OrchestratorWork.Draft, after: [String])], callID: String?, archived: Range<Int>? = nil, at now: Date) throws(OrchestratorRefusal) -> [Int] {
        if let callID {
            guard !callID.isEmpty, callID.utf8.count <= 1024 else { throw OrchestratorRefusal("Invalid dispatch receipt.") }
            if let prior = archived ?? dispatchReceipts?[Self.receiptKey(callID)] {
                guard Self.validBatch(prior), prior.upperBound <= nextNumber else { throw OrchestratorRefusal("Invalid dispatch receipt.") }
                return Array(prior)
            }
            guard asked.count < Int.max - nextNumber, Self.validBatch(nextNumber..<(nextNumber + asked.count)) else {
                throw OrchestratorRefusal("Invalid dispatch batch.")
            }
        }
        var next = self, made: [(title: String, id: Int)] = []
        for (work, after) in asked {
            var draft = work
            for name in after.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                if let earlier = made.last(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) {
                    draft.after.append(earlier.id)
                } else if name.first == "W" || name.first == "w", let id = Int(name.dropFirst()) {
                    draft.after.append(id)
                } else if asked.contains(where: { $0.work.title.caseInsensitiveCompare(name) == .orderedSame }) {
                    throw OrchestratorRefusal("List “\(name)” before “\(work.title)”, which needs it.")
                } else {
                    throw OrchestratorRefusal("“\(name)” names no work. In after, use the exact title of another piece in this call, or earlier work as \"W3\".")
                }
            }
            made.append((work.title, try next.add(draft, at: now)))
        }
        // Until branch handoff is available all edges requiring an unmerged checkout
        // must stay on this Mac. Validate the entire graph before committing any row.
        for (_, id) in made {
            guard let item = next[id], !item.after.isEmpty || item.reviews != nil else { continue }
            for number in [id] + item.after + [item.reviews].compactMap({ $0 }) {
                guard let i = next.index(number), next.work[i].state.isOpen else { continue }
                let row = next.work[i]
                guard row.placement?.remote == nil, row.requestedHost == nil || row.requestedHost == "local" || FleetPlacement.isAuto(row.requestedHost) else {
                    throw OrchestratorRefusal("W\(number) needs a local branch for this dependency. Dispatch the chain locally.")
                }
                next.work[i].requestedHost = "local"
            }
        }
        if let callID {
            if next.dispatchReceipts == nil { next.dispatchReceipts = [:] }
            next.dispatchReceipts?[Self.receiptKey(callID)] = nextNumber..<next.nextNumber
        }
        self = next
        return made.map(\.id)
    }

    /// Adds work to start as soon as what it waits for allows. Checks everything a start could trip on later.
    @discardableResult
    public mutating func add(_ draft: OrchestratorWork.Draft, at now: Date) throws(OrchestratorRefusal) -> Int {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = draft.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !brief.isEmpty else { throw OrchestratorRefusal("Give the work a title and a brief.") }
        for id in draft.after where self[id] == nil { throw OrchestratorRefusal("There is no W\(id) to wait for.") }
        if let target = draft.reviews {
            guard let index = work.firstIndex(where: { $0.id == target }) else { throw OrchestratorRefusal("There is no W\(target) to review.") }
            guard work[index].state.isOpen else { throw OrchestratorRefusal("W\(target) is already settled, so there is nothing to review. A review can only follow work that finished a turn.") }
            guard work[index].branch != nil else { throw OrchestratorRefusal("W\(target) has no branch to review yet.") }
            guard !work.contains(where: { $0.reviews == target && $0.state.isOpen }) else {
                throw OrchestratorRefusal("W\(target) is already being reviewed. Wait for that result.")
            }
            guard work[index].reviewRounds < Self.reviewLimit else {
                throw OrchestratorRefusal("W\(target) has had \(Self.reviewLimit) reviews. Merge it with its known gaps written in the pull request, or finish it as needs_you and say what the person must decide.")
            }
            work[index].reviewRounds += 1
            work[index].updatedAt = now
        }
        guard nextNumber < Int.max - 1 else { throw OrchestratorRefusal("Invalid work number.") }
        let id = nextNumber
        nextNumber += 1
        var item = OrchestratorWork(id: id, title: String(title.prefix(200)), kind: draft.reviews == nil ? draft.kind : .review, spaceID: draft.spaceID, at: now)
        item.brief = brief
        item.requestedHost = draft.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "auto"
        item.model = draft.model
        item.thinking = draft.thinking
        item.after = Array(Set(draft.after)).sorted()
        item.reviews = draft.reviews
        work.append(item)
        return id
    }

    /// Waiting work that nothing holds back, in the order it was asked for. There is no limit on how much runs at once.
    public var startable: [OrchestratorWork] {
        stopped ? [] : work.filter { $0.state == .waiting && $0.placement?.remote == nil && blocker(of: $0) == nil }
    }

    /// The first thing `item` waits for, in words, or nil. Work it follows only has to have a branch to build on and a
    /// thread that isn't writing to it: it need not be merged.
    public func blocker(of item: OrchestratorWork) -> String? {
        for id in item.after {
            guard let earlier = self[id] else { continue }
            switch earlier.state {
            case .merged, .done, .inReview: continue
            case .waiting, .working: return "Waiting for W\(id)"
            case .needsYou: return "Waiting for W\(id), which needs you"
            case .stopped, .failed: return "W\(id) didn’t finish"
            }
        }
        return nil
    }

    /// The branch `item` starts from: the latest unmerged work it follows, or the work it reviews. Nil starts from the project's base.
    public func base(of item: OrchestratorWork) -> String? {
        if let target = item.reviews { return self[target]?.branch }
        return item.after.reversed().compactMap { self[$0] }.first { $0.state == .inReview && $0.branch != nil }?.branch
    }

    /// Asked again as its thread is about to be made: false when it must not start after all. The thread is recorded before it
    /// exists, so nothing it does can come first; the brief stays until it does.
    public mutating func claim(_ id: Int, thread: AgentID, branch: String?, detail: String = "", at now: Date) -> Bool {
        guard !stopped, let index = index(id), work[index].state == .waiting, work[index].placement?.remote == nil, blocker(of: work[index]) == nil else { return false }
        work[index].placement = .local
        work[index].threadID = thread
        work[index].branch = branch
        work[index].set(.working, detail, at: now)
        return true
    }

    /// Its thread exists and has the brief. False when it was stopped meanwhile: that thread must go.
    public mutating func started(_ id: Int, thread: AgentID, model: String?) -> Bool {
        guard let index = index(id), work[index].threadID == thread else { return false }
        if let model { work[index].model = model }
        work[index].brief = nil
        return true
    }

    public mutating func couldNotStart(_ id: Int, thread: AgentID, _ reason: String, at now: Date) {
        guard let index = index(id), work[index].threadID == thread else { return }
        work[index].threadID = nil
        work[index].branch = nil
        work[index].set(.failed, reason, at: now)
        tell(id, .failed, reason, at: now)
    }

    public mutating func refusePlacement(_ id: Int, _ reason: String, at now: Date) {
        guard !stopped, let index = index(id), work[index].state == .waiting else { return }
        work[index].set(.failed, reason, at: now)
        tell(id, .failed, reason, at: now)
    }

    /// A new message went to its thread: it is being worked on again.
    public mutating func resumed(_ id: Int, at now: Date) throws(OrchestratorRefusal) {
        guard let index = index(id) else { throw OrchestratorRefusal("There is no W\(id).") }
        guard work[index].threadID != nil else { throw OrchestratorRefusal("W\(id) has no thread to write to\(work[index].state == .waiting ? " yet." : ": it was closed. Start new work instead.")") }
        work[index].set(.working, "", at: now)
        updates.removeAll { $0.work == id }
    }

    // MARK: What its threads did

    /// The thread's turn ended with `text`, its last message.
    public mutating func turnEnded(_ thread: AgentID, text: String, pullRequest: OrchestratorPullRequest?, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return }
        if let pullRequest { work[index].pullRequest = pullRequest }
        // A person writing in the thread of work that is already settled changes nothing here.
        guard work[index].state == .working || work[index].state == .needsYou else { return }
        let change = work[index].kind == .change
        work[index].set(change ? .inReview : .done, OrchestratorWork.firstLine(text), at: now)
        tell(work[index].id, .finished, text, at: now)
    }

    public mutating func turnFailed(_ thread: AgentID, _ reason: String, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].state == .working else { return }
        work[index].set(.failed, OrchestratorWork.firstLine(reason), at: now)
        tell(work[index].id, .failed, reason, at: now)
    }

    /// Only the person can move it on (a question in its thread, or a limit with no approved model left).
    public mutating func needsPerson(_ thread: AgentID, _ reason: String, tellLead: Bool, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].state == .working || work[index].state == .failed else { return }
        work[index].set(.needsYou, OrchestratorWork.firstLine(reason), at: now)
        if tellLead { tell(work[index].id, .needsYou, reason, at: now) }
    }

    /// Its thread works again after a question was answered or a limit passed.
    public mutating func workingAgain(_ thread: AgentID, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }),
              [.needsYou, .failed, .inReview].contains(work[index].state) else { return }
        work[index].set(.working, "", at: now)
    }

    /// No sign of life for a while. Said once per stretch of work.
    public mutating func quiet(_ thread: AgentID, minutes: Int, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }), work[index].state == .working, !work[index].reminded else { return }
        work[index].reminded = true
        work[index].detail = "Quiet for \(minutes) min"
        tell(work[index].id, .quiet, "No activity for \(minutes) minutes.", at: now)
    }

    /// What GitHub says of its pull request. Merged is only ever learned here, never taken from an agent's word.
    /// True when this is news of a merge.
    @discardableResult
    public mutating func pullRequestSeen(_ thread: AgentID, _ seen: OrchestratorPullRequest, at now: Date) -> Bool {
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return false }
        let before = work[index].pullRequest
        guard before != seen || (seen.merged && work[index].state != .merged) else { return false }
        work[index].pullRequest = seen
        guard seen.merged, work[index].state != .merged else { return false }
        work[index].set(.merged, "", at: now)
        updates.removeAll { $0.work == work[index].id }
        trim()
        return true
    }

    /// The lead settles work that has no merge to wait for.
    public mutating func settle(_ id: Int, _ state: OrchestratorWork.State, note: String, at now: Date) throws(OrchestratorRefusal) {
        guard let index = index(id) else { throw OrchestratorRefusal("There is no W\(id).") }
        guard work[index].state != .merged else { throw OrchestratorRefusal("W\(id) is already merged.") }
        if case .fleet(var remote) = work[index].placement {
            remote.uncertain = nil
            work[index].placement = .fleet(remote)
        }
        work[index].set(state, OrchestratorWork.firstLine(note), at: now)
        updates.removeAll { $0.work == id }
        trim()
    }

    /// Its thread was closed or deleted. The row stays; unfinished work is stopped, since nobody is doing it.
    public mutating func threadGone(_ thread: AgentID, at now: Date) {
        guard let index = work.firstIndex(where: { $0.threadID == thread }) else { return }
        work[index].threadID = nil
        if work[index].state.isOpen { work[index].set(.stopped, "Its thread was deleted", at: now) }
    }

    /// Stops everything: waiting work never starts. Returns the threads to stop.
    public mutating func stop(at now: Date) -> [AgentID] {
        stopped = true
        updates.removeAll()
        var threads: [AgentID] = []
        for index in work.indices where [.waiting, .working].contains(work[index].state) || work[index].followsRemote {
            // One still being made has nothing to stop: `started` refuses it, and a resume starts it afresh.
            if work[index].brief != nil { work[index].threadID = nil } else if let thread = work[index].threadID { threads.append(thread) }
            work[index].set(.stopped, Self.stoppedByPerson, at: now)
        }
        return threads
    }

    static let stoppedByPerson = "Stopped by you"

    /// The person lets it go on. Work that never started is back in line; work a stop interrupted is returned, for the lead to take
    /// up again: only it can tell each thread what still holds.
    public mutating func resume(at now: Date) -> [OrchestratorWork] {
        stopped = false
        for index in work.indices where work[index].state == .stopped && work[index].detail == Self.stoppedByPerson && work[index].threadID == nil && work[index].brief != nil {
            work[index].wait(at: now)
        }
        return work.filter { $0.state == .stopped && $0.detail == Self.stoppedByPerson && $0.threadID != nil }
    }

    /// Finished turns the lead was told of and has done nothing about, each named once.
    public mutating func unattended() -> [OrchestratorWork] {
        guard updates.isEmpty, !work.contains(where: { $0.state == .working }) else { return [] }
        let left = work.indices.filter { [.inReview, .failed].contains(work[$0].state) && !work[$0].reminded }
        for index in left { work[index].reminded = true }
        return left.map { work[$0] }
    }

    /// Threads whose work is over and heard of: closed once the lead rests. Not what the person stopped, which they may resume.
    public var finishedThreads: [AgentID] {
        work.compactMap { item in
            guard !item.state.isOpen, item.detail != Self.stoppedByPerson, !updates.contains(where: { $0.work == item.id }) else { return nil }
            return item.threadID
        }
    }

    private func index(_ id: Int) -> Int? { work.firstIndex { $0.id == id } }

    mutating func tell(_ id: Int, _ kind: OrchestratorUpdate.Kind, _ text: String, at now: Date) {
        updates.removeAll { $0.work == id }
        updates.append(OrchestratorUpdate(work: id, kind: kind, text: String(text.suffix(OrchestratorUpdate.textLimit)), at: now))
    }

    private mutating func trim() {
        let settled = work.filter { !$0.state.isOpen && $0.threadID == nil }
        guard settled.count > Self.settledLimit else { return }
        let old = Set(settled.prefix(settled.count - Self.settledLimit).map(\.id))
        work.removeAll { old.contains($0.id) }
    }
}

/// A call the lead made that can't be done, in words it can act on.
public struct OrchestratorRefusal: Error, Equatable, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The pull request of a piece of work, as GitHub last said.
public struct OrchestratorPullRequest: Codable, Hashable, Sendable {
    public var number: Int
    public var url: String
    public var merged: Bool

    public init(number: Int, url: String, merged: Bool) {
        self.number = number
        self.url = url
        self.merged = merged
    }
}

/// Something the lead has to hear: at most one per piece of work, the latest.
public struct OrchestratorUpdate: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case finished, failed, needsYou, quiet }
    /// The end of a long message is what says how it went.
    public static let textLimit = 6000

    public var work: Int
    public var kind: Kind
    public var text: String
    public var at: Date
}

/// One piece of work an Orchestrator gave out: a thread of its own, and for a change its own branch and pull request.
public struct OrchestratorWork: Identifiable, Codable, Hashable, Sendable {
    /// What it is for. Only a change is expected to end in a merge.
    public enum Kind: String, Codable, Sendable { case change, research, review }

    public enum State: String, Codable, Sendable {
        /// Not started: it follows other work.
        case waiting
        case working
        /// Its thread finished a turn: the lead reads it, has it reviewed, sends it back or merges it.
        case inReview
        /// Only the person can move it on.
        case needsYou
        /// GitHub says so.
        case merged
        /// Finished with nothing to merge.
        case done
        case failed
        case stopped

        public var isOpen: Bool { [.waiting, .working, .inReview, .needsYou, .failed].contains(self) }
    }

    public struct Draft: Sendable {
        public var title: String
        public var brief: String
        public var kind: Kind
        public var spaceID: SpaceID
        public var model: String?
        public var thinking: ThinkingLevel?
        /// Work this builds on.
        public var after: [Int]
        public var host: String?
        /// Work this reviews.
        public var reviews: Int?

        public init(title: String, brief: String, kind: Kind = .change, spaceID: SpaceID, model: String? = nil,
                    thinking: ThinkingLevel? = nil, after: [Int] = [], reviews: Int? = nil, host: String? = nil) {
            self.title = title
            self.brief = brief
            self.kind = kind
            self.spaceID = spaceID
            self.model = model
            self.thinking = thinking
            self.after = after
            self.host = host
            self.reviews = reviews
        }
    }

    /// Short and per lead, for people and models to say: "W3".
    public let id: Int
    public var title: String
    public var kind: Kind
    public var spaceID: SpaceID
    public private(set) var state: State = .waiting
    /// One line on where it is, or how it ended. Empty when the state says it all.
    public var detail = ""
    /// Missing on pre-Fleet work, which stays local. Remote IDs never enter the local thread namespace.
    public var requestedHost: String?
    public var placement: OrchestratorPlacement?
    /// The thread doing it; nil before it starts and after it is closed.
    public var threadID: AgentID?
    public var branch: String?
    public var model: String?
    public var thinking: ThinkingLevel?
    public var after: [Int] = []
    public var reviews: Int?
    public var reviewRounds = 0
    public var pullRequest: OrchestratorPullRequest?
    /// Kept only until its thread has it.
    public var brief: String?
    /// The lead was already reminded of it in this state.
    public var reminded = false
    public var createdAt: Date
    public var updatedAt: Date

    init(id: Int, title: String, kind: Kind, spaceID: SpaceID, at now: Date) {
        self.id = id
        self.title = title
        self.kind = kind
        self.spaceID = spaceID
        createdAt = now
        updatedAt = now
    }

    mutating func set(_ state: State, _ detail: String, at now: Date) {
        self.state = state
        self.detail = detail
        reminded = false
        updatedAt = now
    }

    /// Back in line, after a start that a restart cut short.
    public mutating func wait(at now: Date) {
        threadID = nil
        branch = nil
        set(.waiting, "", at: now)
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first { !$0.allSatisfy { $0.isWhitespace } } ?? ""
        return String(line.trimmingCharacters(in: CharacterSet(charactersIn: "#*- ").union(.whitespaces)).prefix(160))
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, kind, spaceID, state, detail, threadID, branch, model, thinking, after, reviews, reviewRounds
        case pullRequest, brief, reminded, createdAt, updatedAt, requestedHost, placement
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestedHost = try c.decodeIfPresent(String.self, forKey: .requestedHost)
        placement = try c.decodeIfPresent(OrchestratorPlacement.self, forKey: .placement)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        // A kind or state from a newer build must not lose the whole workspace.
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .change
        spaceID = try c.decode(SpaceID.self, forKey: .spaceID)
        state = (try? c.decode(State.self, forKey: .state)) ?? .stopped
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        threadID = try c.decodeIfPresent(AgentID.self, forKey: .threadID)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        thinking = try? c.decodeIfPresent(ThinkingLevel.self, forKey: .thinking)
        after = try c.decodeIfPresent([Int].self, forKey: .after) ?? []
        reviews = try c.decodeIfPresent(Int.self, forKey: .reviews)
        reviewRounds = try c.decodeIfPresent(Int.self, forKey: .reviewRounds) ?? 0
        pullRequest = try? c.decodeIfPresent(OrchestratorPullRequest.self, forKey: .pullRequest)
        brief = try c.decodeIfPresent(String.self, forKey: .brief)
        reminded = try c.decodeIfPresent(Bool.self, forKey: .reminded) ?? false
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
}
