import Foundation

/// Where a dispatch goes: a pure function of what the sending Mac knows of every Mac, with no I/O.
/// It reuses slice 3a's room (`FleetRoom`: the skips, the score, the 1.5x margin) and adds only
/// what dispatching needs: the repo, readiness and a named Mac. Every decision carries reason
/// codes (`FleetPlacementReason`), never prose.
///
/// A named Mac bypasses scoring and nothing else: a named Mac that lacks a tool this dispatch needs is refused with that
/// reason, never quietly swapped for another. Only git, and Xcode for a repository with an Xcode project, are needed: the
/// command of an MCP server a Mac lacks never decides where work goes (the thread starts without that server). A Mac that lacks the repository is not refused: it clones
/// it first (slice 4f), so Auto weighs that as a cost (`cloneMargin`) and a named Mac just clones.
public enum FleetPlacement {
    /// A Mac without the repository clones it before the work starts: a download and a checkout. Auto counts that as a cost by
    /// dividing such a Mac's score by this, so it beats a Mac that has the repo only by the same clear margin that work needs to
    /// leave this Mac (`FleetRoom.moveMargin`, 1.5x): noisy samples must not send work to a clone for a few points of room.
    public static let cloneMargin = FleetRoom.moveMargin

    /// The detail of `hostNotReady` for a Mac that listed its models and has none (`Mac.startsNothing`).
    public static let noModels = "a signed-in model"

    /// Whether the folder holds an Xcode project or workspace at its top level: what a dispatch of that repository needs Xcode for.
    public static func hasXcodeProject(atPath folder: String, fileManager: FileManager = .default) -> Bool {
        let names = (try? fileManager.contentsOfDirectory(atPath: (folder as NSString).expandingTildeInPath)) ?? []
        return names.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
    }

    /// Something a Mac lacks (`FleetReadinessReport`).
    public enum Lack: Hashable, Sendable {
        /// Every dispatch needs git.
        case git
        /// Only a dispatch of a repository with an Xcode project needs Xcode.
        case xcode
        /// The command of an MCP server (its name): never needed to place work; the thread starts without that server.
        case mcpCommand(String)
        /// A model provider (its id) that can't start or refuses its sign-in there (Fleet ▸ Check): a thread on one of its models isn't placed on that Mac.
        case provider(String)
        /// A Mac on a Shepherd that doesn't hold the fleet's designs (`fleet.designs.v2`): a thread that starts with pieces of them isn't
        /// placed there. The sender sets it from the link; no report carries it.
        case sharedDesigns
        /// A Mac on a Shepherd that can't run a Goal loop's step for another Mac (`fleet.dispatch.loop.v1`): a loop step isn't placed there.
        /// The sender sets it from the link; no report carries it.
        case loopSteps

        /// What a person or a thread is told it lacks.
        public var name: String {
            switch self {
            case .git: "git"
            case .xcode: "Xcode"
            case .mcpCommand(let command): command
            case .provider(let id): "\(id) models"
            case .sharedDesigns: "a Shepherd that shares designs"
            case .loopSteps: "a Shepherd that runs loop steps"
            }
        }
    }

    /// One Mac as the sender sees it.
    public struct Mac: Sendable, Hashable {
        public var hostID: UUID
        public var name: String
        /// The sending Mac itself.
        public var isLocal: Bool
        /// Its link is up (this Mac always is).
        public var connected: Bool
        /// It holds a checkout of the repo; nil when it hasn't said (no readiness report yet). False means it would clone it first.
        public var hasRepo: Bool?
        /// What it lacks (`FleetReadinessReport.lacks`).
        public var lacks: [Lack]
        /// The models it can start now (`FleetReadinessReport.models`): pi's bare, another harness's led by its id. Nil when it hasn't said,
        /// which refuses no model.
        public var models: [String]?
        /// The harnesses whose models it couldn't verify (`FleetReadinessReport.unverifiedHarnesses`): unknown, so no model of theirs is
        /// refused here. That Mac decides when the work arrives.
        public var unverified: Set<String>
        public var sample: FleetPressureSample?
        /// Seconds since the sample arrived, by the sender's clock.
        public var sampleAge: TimeInterval?
        public var weight: FleetSendWeight
        /// Dispatches this sender has sent there that haven't started: counted on top of the
        /// sample's own reservations, so two dispatches in one moment don't pick one Mac.
        public var inFlight: Int

        public init(hostID: UUID, name: String, isLocal: Bool = false, connected: Bool = true, hasRepo: Bool? = nil,
                    lacks: [Lack] = [], sample: FleetPressureSample? = nil, sampleAge: TimeInterval? = nil,
                    weight: FleetSendWeight = .normal, inFlight: Int = 0, models: [String]? = nil, unverified: Set<String> = []) {
            self.models = models
            self.unverified = unverified
            self.hostID = hostID
            self.name = name
            self.isLocal = isLocal
            self.connected = connected
            self.hasRepo = hasRepo
            self.lacks = lacks
            self.sample = sample
            self.sampleAge = sampleAge
            self.weight = weight
            self.inFlight = inFlight
        }

        /// What it lacks that this dispatch needs: git, Xcode when the repository has an Xcode project, and the provider of the thread's model
        /// when it can't start there.
        public func problems(needsXcode: Bool, provider: String? = nil) -> [String] {
            (startsNothing ? [FleetPlacement.noModels] : []) + lacks.filter { lack in
                switch lack {
                case .git: true
                case .xcode: needsXcode
                case .provider(let id): id == provider
                case .sharedDesigns, .loopSteps: true
                case .mcpCommand: false
                }
            }.map(\.name)
        }

        /// It listed what it can start, verified every harness, and nothing came of it: no thread starts there, whatever its model.
        public var startsNothing: Bool { models?.isEmpty == true && unverified.isEmpty }

        /// It said which models it can start, and `model` isn't one of them as that Mac would resolve it (`LaunchInventory.resolve`): a
        /// model with its harness ("kestrel:anthropic/x", "pi:anthropic/x") needs that harness's row, a bare one any harness's. A harness
        /// it couldn't verify refuses nothing: unknown is not missing.
        public func lacks(model: String?) -> Bool {
            guard let model, let models else { return false }
            let asked = AgentEngine.parseLaunch(model)
            if let engine = asked.engine { if unverified.contains(engine.rawValue) { return false } } else if !unverified.isEmpty { return false }
            return !models.contains { row in
                let offered = AgentEngine.parse(row)
                return offered.model == asked.model && (asked.engine == nil || asked.engine == offered.engine)
            }
        }

        /// The MCP commands it lacks: the thread starts without those servers.
        public var withoutCommands: [String] {
            lacks.compactMap { if case .mcpCommand(let command) = $0 { command } else { nil } }
        }
    }

    public enum Outcome: Hashable, Sendable {
        /// Send it to `hostID`.
        case place(hostID: UUID, reasons: [FleetPlacementReason])
        /// No Mac has room now: wait, and decide again when a sample changes.
        case waitForRoom
        /// The named Mac isn't connected: wait for it.
        case waitForWake(hostID: UUID, reasons: [FleetPlacementReason])
        /// Refused: a `FleetDispatchCode` and a detail.
        case refuse(code: String, detail: String?)
    }

    /// Finds the Mac a person or thread named: by name (any case) or by id.
    public static func named(_ host: String, in macs: [Mac]) -> Mac? {
        let wanted = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return macs.first { $0.name.lowercased() == wanted || $0.hostID.uuidString.lowercased() == wanted }
    }

    /// Whether `host` asks for Auto: nothing, or the word.
    public static func isAuto(_ host: String?) -> Bool {
        guard let host else { return true }
        let word = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return word.isEmpty || word == "auto"
    }

    /// `needsXcode`: the dispatch's repository has an Xcode project at its top level. `provider`: the provider of the thread's model
    /// (the part of "anthropic/claude-x" before the slash), nil when the thread takes the default. `model`: the thread's model, which a Mac
    /// whose pi can't start it never takes (Auto passes it by; a named one refuses it with `modelMissing`).
    public static func place(host: String?, macs: [Mac], needsXcode: Bool = false, provider: String? = nil, model: String? = nil,
                             batteryCountsHalf: Bool = true, observed: (history: FleetReliability.History, now: Date)? = nil) -> Outcome {
        let provider = Self.provider(ofModel: model) ?? provider
        return isAuto(host) ? auto(macs, needsXcode: needsXcode, provider: provider, model: model, batteryCountsHalf: batteryCountsHalf, observed: observed)
            : named(host ?? "", macs, needsXcode: needsXcode, provider: provider, model: model)
    }

    /// The provider of a model id: "anthropic" for "anthropic/claude-x"; nil for a bare name.
    public static func provider(ofModel model: String?) -> String? {
        guard let listed = model else { return nil }
        let model = AgentEngine.parseLaunch(listed).model
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex else { return nil }
        return String(model[..<slash])
    }

    // MARK: Named

    private static func named(_ host: String, _ macs: [Mac], needsXcode: Bool, provider: String?, model: String?) -> Outcome {
        guard let mac = named(host, in: macs) else { return .refuse(code: FleetDispatchCode.noSuchHost, detail: host) }
        let reasons = [FleetPlacementReason(.named)]
        // A Mac that can't be reached is waited for; what it holds is checked when it answers.
        guard mac.connected else { return .waitForWake(hostID: mac.hostID, reasons: reasons) }
        if let problem = mac.problems(needsXcode: needsXcode, provider: provider).first { return .refuse(code: FleetDispatchCode.hostNotReady, detail: problem) }
        if mac.lacks(model: model), let model { return .refuse(code: FleetDispatchCode.modelMissing, detail: model) }
        // Connected but not yet heard from: there is nothing to check the repo against.
        if mac.hasRepo == nil { return .refuse(code: FleetDispatchCode.hostNotReady, detail: "unknown") }
        // A Mac without the repo clones it, then runs the work.
        return .place(hostID: mac.hostID, reasons: mac.hasRepo == false ? reasons + [FleetPlacementReason(.willClone)] : reasons)
    }

    // MARK: Auto

    private static func auto(_ macs: [Mac], needsXcode: Bool, provider: String?, model: String?, batteryCountsHalf: Bool,
                             observed: (history: FleetReliability.History, now: Date)?) -> Outcome {
        // A Mac that hasn't said whether it has the repo isn't known to take work; one that says it lacks it clones it.
        let withRepo = macs.filter { $0.hasRepo != nil }
        guard !withRepo.isEmpty else { return .refuse(code: FleetDispatchCode.repoMissing, detail: nil) }
        let usable = withRepo.filter { $0.connected && $0.problems(needsXcode: needsXcode, provider: provider).isEmpty && !$0.lacks(model: model) }
        guard !usable.isEmpty else {
            // Every Mac that could take it is up and missing a tool: waiting won't fix that.
            if withRepo.allSatisfy({ $0.connected && !$0.problems(needsXcode: needsXcode, provider: provider).isEmpty }), let problem = withRepo.first?.problems(needsXcode: needsXcode, provider: provider).first {
                return .refuse(code: FleetDispatchCode.hostNotReady, detail: problem)
            }
            // Nor will it give a Mac a model its pi doesn't have.
            if let model, withRepo.allSatisfy({ $0.connected && ($0.lacks(model: model) || !$0.problems(needsXcode: needsXcode, provider: provider).isEmpty) }) {
                return .refuse(code: FleetDispatchCode.modelMissing, detail: model)
            }
            return .waitForRoom
        }

        var counted: [(mac: Mac, score: Double)] = []
        var localSkip: String?
        for mac in usable {
            guard var sample = mac.sample, let age = mac.sampleAge else {
                if mac.isLocal { localSkip = FleetRoom.Skip.stale.rawValue }
                continue
            }
            if let skip = FleetRoom.skip(sample, age: age, weight: mac.weight) {
                if mac.isLocal { localSkip = skip.rawValue }
                continue
            }
            sample.reserved += mac.inFlight
            counted.append((mac, FleetRoom.score(sample, weight: mac.weight, batteryCountsHalf: batteryCountsHalf)))
        }
        // A local Mac that isn't usable at all (a tool missing here) is left out for that.
        if let local = withRepo.first(where: \.isLocal), !usable.contains(where: \.isLocal),
           !local.problems(needsXcode: needsXcode, provider: provider).isEmpty || local.lacks(model: model) { localSkip = "notReady" }

        let local = usable.first(where: \.isLocal)
        // The clone is a cost: a Mac without the repo counts for its score over `cloneMargin`.
        let candidates = counted.map { FleetRoom.Candidate(id: $0.mac.hostID, score: $0.mac.hasRepo == false ? $0.score / cloneMargin : $0.score) }
        guard let baseline = FleetRoom.nextGoesTo(candidates, local: local?.hostID) else { return .waitForRoom }
        // Only orchestrated Auto supplies observations. Compare the actual decisions, including the move margin.
        var winnerID = baseline
        if let observed {
            let adjusted = observed.history.prefer(candidates, local: local?.hostID, now: observed.now)
            winnerID = FleetRoom.nextGoesTo(adjusted, local: local?.hostID) ?? baseline
        }

        let scores = Dictionary(uniqueKeysWithValues: counted.map { ($0.mac.hostID, $0.score) })
        var reasons: [FleetPlacementReason] = []
        let localScore = local.flatMap { scores[$0.hostID] }
        if let localSkip, localScore == nil || localScore == 0 { reasons.append(FleetPlacementReason(.localIneligible, skip: localSkip)) }
        let others = counted.filter { $0.score > 0 && $0.mac.hostID != winnerID }
        // What the winner is running, as it said: the log says "no builds running" of it.
        let commands = counted.first { $0.mac.hostID == winnerID }?.mac.sample?.commandAgents
        if winnerID != baseline {
            reasons.append(FleetPlacementReason(.observedAvailability, commands: commands))
        } else if winnerID == local?.hostID, let localScore, localScore > 0 {
            // Stayed here: because nothing else counted, or because the best peer didn't clear the margin.
            if let best = others.map(\.score).max(), best > localScore {
                reasons.append(FleetPlacementReason(.keptLocal, ratio: best / localScore, commands: commands))
            } else {
                reasons.append(FleetPlacementReason(others.isEmpty ? .onlyChoice : .mostRoom, commands: commands))
            }
        } else if let localScore, localScore > 0, let winnerScore = scores[winnerID] {
            reasons.append(FleetPlacementReason(.mostRoom, ratio: winnerScore / localScore, commands: commands))
        } else {
            reasons.append(FleetPlacementReason(others.isEmpty ? .onlyChoice : .mostRoom, commands: commands))
        }
        if counted.first(where: { $0.mac.hostID == winnerID })?.mac.hasRepo == false { reasons.append(FleetPlacementReason(.willClone)) }
        return .place(hostID: winnerID, reasons: reasons)
    }
}
