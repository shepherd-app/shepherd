import Foundation

/// How reliably this Mac has reached each paired Mac, from what its own Fleet links saw and nothing else: a small, bounded
/// preference that Auto may multiply a peer's room score by, so that of two Macs with about the same room the one that has
/// stayed reachable takes the longer work. Pure: the caller supplies the observations and the clock.
///
/// What it never does:
/// - It never leaves a Mac out, and never outweighs room: the preference stays in `floor...1`, so a Mac with clearly more room
///   still wins, and every rule of `FleetRoom` and `FleetPlacement` (skips, weights, reservations, the clone and move margins)
///   applies to the scores as before.
/// - It never raises a score, and never touches this Mac's own: the move margin can only get harder to clear, never easier.
/// - It never blames a peer for what this Mac did: time this Mac wasn't watching (asleep, offline, Fleet off, quit) is
///   `unobserved` and counts for nothing, as does a gap shorter than `blip`.
/// - It never reads a Mac with no history, or little, as unreliable: every Mac starts with `benefitOfDoubt` of reachable time,
///   and a Mac reachable `reliableShare` of the time or more is as good as one always reachable.
/// - It holds nothing but a host id, one of three words and a time: no name, address, network or reason, and none of it
///   leaves this Mac.
public enum FleetReliability {
    /// How far back observations count.
    public static let window: TimeInterval = 7 * 24 * 3600
    /// The least a peer's score is multiplied by, however unreachable it has been.
    public static let floor = 0.85
    /// Reachable time every Mac is credited with before anything is known of it: about 40 minutes of seeing it unreachable and
    /// nothing else are needed before its preference moves at all.
    public static let benefitOfDoubt: TimeInterval = 6 * 3600
    /// A Mac reachable this share of the watched time, or more, gets the full preference: only a clearly unreliable one is passed by.
    public static let reliableShare = 0.9
    /// An unreachable stretch shorter than this counts for nothing: a link that drops and redials (a network change, this Mac
    /// waking with dead connections) is not the peer being away.
    public static let blip: TimeInterval = 120
    /// The most observations a `History` keeps, over all Macs.
    public static let historyLimit = 2000

    /// What this Mac's link to a paired Mac was seen to do.
    public enum Kind: String, Codable, Hashable, Sendable {
        /// The link is up.
        case reachable
        /// The link went down, or a dial failed, while this Mac was awake, online and trying.
        case unreachable
        /// This Mac stopped watching (it sleeps, lost its own network, turned Fleet off or quits): until the next observation
        /// nothing is known of the peer, and nothing is held against it.
        case unobserved
    }

    /// One thing seen of one paired Mac, stamped by this Mac's clock.
    public struct Observation: Codable, Hashable, Sendable {
        public var hostID: UUID
        public var kind: Kind
        public var at: Date

        public init(hostID: UUID, kind: Kind, at: Date) {
            self.hostID = hostID
            self.kind = kind
            self.at = at
        }
    }

    /// What the observations of one Mac add up to inside the window.
    public struct Standing: Hashable, Sendable {
        /// Seconds its link was up.
        public var reachable: TimeInterval
        /// Seconds its link was down while this Mac was watching, blips left out.
        public var unreachable: TimeInterval

        public init(reachable: TimeInterval = 0, unreachable: TimeInterval = 0) {
            self.reachable = reachable
            self.unreachable = unreachable
        }

        /// The share of the watched time it was reachable, with `benefitOfDoubt` counted as reachable: 1 with no history.
        public var availability: Double {
            let good = max(0, reachable) + FleetReliability.benefitOfDoubt
            return good / (good + max(0, unreachable))
        }

        /// What Auto multiplies its score by: 1 at `reliableShare` or better, falling in a line to `floor` for a Mac never reachable.
        public var preference: Double {
            let share = min(1, availability / FleetReliability.reliableShare)
            guard share.isFinite else { return 1 }
            return FleetReliability.floor + (1 - FleetReliability.floor) * max(0, share)
        }
    }

    /// The standing of `hostID` at `now`. `observations` are in the order they were made; those of other Macs and those stamped
    /// after `now` are passed over. The last one holds until `now`; before the first, nothing is known.
    public static func standing(of hostID: UUID, in observations: [Observation], now: Date) -> Standing {
        let mine = observations.filter { $0.hostID == hostID && $0.at <= now }
        let start = now.addingTimeInterval(-window)
        var standing = Standing()
        for (index, observation) in mine.enumerated() {
            let end = index + 1 < mine.count ? mine[index + 1].at : now
            // A clock set back between two observations gives a stretch no length.
            let seconds = min(end, now).timeIntervalSince(max(observation.at, start))
            guard seconds > 0 else { continue }
            switch observation.kind {
            case .reachable: standing.reachable += seconds
            // The blip is judged on the whole stretch, not the part of it inside the window.
            case .unreachable: if end.timeIntervalSince(observation.at) >= blip { standing.unreachable += seconds }
            case .unobserved: break
            }
        }
        return standing
    }

    /// What Auto multiplies the score of `hostID` by, in `floor...1`: 1 for a Mac with no history.
    public static func preference(for hostID: UUID, in observations: [Observation], now: Date) -> Double {
        standing(of: hostID, in: observations, now: now).preference
    }

    /// `candidates` with each peer's score multiplied by its preference. `local` (this Mac, always reachable from itself) and a
    /// Mac with no history keep theirs. The result goes to `FleetRoom.nextGoesTo` as the scores did.
    public static func prefer(_ candidates: [FleetRoom.Candidate], local: UUID?, observations: [Observation], now: Date) -> [FleetRoom.Candidate] {
        candidates.map { candidate in
            guard candidate.id != local else { return candidate }
            return FleetRoom.Candidate(id: candidate.id, score: candidate.score * preference(for: candidate.id, in: observations, now: now))
        }
    }

    /// The observations a host keeps: in order, without repeats, no older than the window needs and no more than `historyLimit`.
    public struct History: Codable, Hashable, Sendable {
        public private(set) var observations: [Observation]

        public init(observations: [Observation] = []) {
            self.observations = []
            for observation in observations { append(observation.kind, of: observation.hostID, at: observation.at) }
            if let newest = self.observations.map(\.at).max() { prune(now: newest) }
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(observations: try container.decodeIfPresent([Observation].self, forKey: .observations) ?? [])
        }

        /// Records what was seen of `hostID` at `now`. The same thing seen twice running is kept once; a clock set back never
        /// puts an observation before the one it follows.
        public mutating func record(_ kind: Kind, of hostID: UUID, at now: Date) {
            append(kind, of: hostID, at: now)
            prune(now: now)
        }

        private mutating func append(_ kind: Kind, of hostID: UUID, at now: Date) {
            let last = observations.last { $0.hostID == hostID }
            guard last?.kind != kind else { return }
            observations.append(Observation(hostID: hostID, kind: kind, at: max(now, last?.at ?? now)))
        }

        /// This Mac stops watching at `now` (it is about to sleep, lost its own network, turned Fleet off, quits): every Mac it
        /// was watching becomes `unobserved`. Called again at launch with the last time this host is known to have run, it keeps
        /// time the host wasn't running from counting for or against anyone.
        public mutating func stopWatching(at now: Date) {
            var seen: Set<UUID> = []
            for hostID in observations.map(\.hostID) where seen.insert(hostID).inserted { record(.unobserved, of: hostID, at: now) }
        }

        /// Forgets a Mac that left the fleet.
        public mutating func forget(_ hostID: UUID) {
            observations.removeAll { $0.hostID == hostID }
        }

        /// Drops what no longer counts at `now`: everything a Mac's last observation before the window made obsolete, and the
        /// oldest over `historyLimit`.
        public mutating func prune(now: Date) {
            let start = now.addingTimeInterval(-FleetReliability.window)
            var held: Set<UUID> = []
            var kept: [Observation] = []
            for observation in observations.reversed() {
                // Inside the window, or the newest before it: what the Mac was doing as the window opens.
                if observation.at >= start || held.insert(observation.hostID).inserted { kept.append(observation) }
            }
            observations = Array(kept.reversed().suffix(FleetReliability.historyLimit))
        }

        public func standing(of hostID: UUID, now: Date) -> Standing {
            FleetReliability.standing(of: hostID, in: observations, now: now)
        }

        public func preference(for hostID: UUID, now: Date) -> Double {
            FleetReliability.preference(for: hostID, in: observations, now: now)
        }

        public func prefer(_ candidates: [FleetRoom.Candidate], local: UUID?, now: Date) -> [FleetRoom.Candidate] {
            FleetReliability.prefer(candidates, local: local, observations: observations, now: now)
        }
    }
}
