import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdSidebar

// Goal loops on the Mac (Settings ▸ Experiments ▸ Loops): each loop's cycles, readings and journal
// as its host keeps them (`loops.v1`), read while Loops is on, and the controls a person has over
// a cycle. Every control names the cycle revision it acts on; a host that moved past it refuses
// with `stale_revision`, and the loop is read again. While Loops is off nothing here is read.

/// A Goal loop as the Mac last read it from its host.
struct LoopRecord: Equatable {
    /// Its newest cycles, oldest first.
    var cycles: [LoopCycle] = []
    /// Its metric's readings, oldest first.
    var readings: [LoopReading] = []
    /// Its journal's newest entries, newest first: a page, and the older pages read since.
    var journal: [LoopJournalEntry] = []
    /// Older entries are on the host than `journal` holds (Show older entries).
    var journalHasMore = false
    /// Why part of it couldn't be read: the host's damaged-file message, or skipped journal lines.
    var problem: String?

    var latest: LoopCycle? { cycles.last }
}

/// The loop page's tabs.
enum LoopPageTab: String, CaseIterable, Hashable {
    case cycle, journal, runs
}

extension ShepherdViewModel {
    /// How many cycles and journal entries a loop's page reads.
    static let loopCycleLimit = 20
    static let loopJournalLimit = 200

    /// Settings ▸ Experiments ▸ Loops.
    var loopsEnabled: Bool { settings.loopsEnabled }

    /// The automation as its host saved it.
    func savedAutomation(_ key: AutomationKey) -> Automation? {
        automationHosts.first { $0.id == key.host }?.state.automations.first { $0.id == key.automation }
    }

    /// A Goal loop, while Loops is on (off, it is an automation like any other).
    func isGoalLoop(_ key: AutomationKey) -> Bool {
        loopsEnabled && savedAutomation(key)?.loop != nil
    }

    /// Where a loop's requests go: This Mac's background host for its own, else its host while it
    /// is connected and serves loops.
    func loopHostKey(_ key: AutomationKey) -> AutomationKey? {
        if key.host == PageHost.localID { return localAutomationKey(key.automation) }
        let served = remoteHosts.connections.contains { $0.id == key.host && $0.phase == .connected && $0.supportsLoops }
        return served ? key : nil
    }

    /// A host that serves loops: New loop offers Goal and the built-ins there.
    func loopsServed(_ host: UUID) -> Bool {
        host == PageHost.localID || remoteHosts.connections.contains { $0.id == host && $0.supportsLoops }
    }

    func loopRequest(_ key: AutomationKey, _ request: RemoteAutomationRequest) async throws -> RemoteAutomationResult {
        guard let target = loopHostKey(key) else { throw RemoteHostClientError.disconnected }
        return try await remoteHosts.automation(target, request: request)
    }

    /// Every Goal loop on every host, This Mac's first.
    var goalLoopKeys: [AutomationKey] {
        automationHosts.flatMap { host in
            host.state.automations.filter { $0.loop != nil }.map { AutomationKey(host: host.id, automation: $0.id) }
        }
    }

    /// Reads every Goal loop (`host` nil) or one host's, and This Mac's digest. Gone loops drop.
    func loadLoops(host: UUID? = nil) async {
        guard loopsEnabled else { return }
        let keys = goalLoopKeys.filter { host == nil || $0.host == host }
        for key in keys { await loadLoop(key) }
        for key in loopRecords.keys where (host == nil || key.host == host) && !keys.contains(key) { loopRecords[key] = nil }
        if host == nil || host == PageHost.localID { await loadLoopDigest() }
    }

    /// Reads one loop's cycles, readings and journal. A host that can't answer keeps what was read
    /// before and says why.
    func loadLoop(_ key: AutomationKey) async {
        guard loopsEnabled, loopHostKey(key) != nil else { return }
        var record = loopRecords[key] ?? LoopRecord()
        do {
            if case .cycles(let cycles) = try await loopRequest(key, .cycles(limit: Self.loopCycleLimit)) {
                record.cycles = cycles.sorted { $0.number < $1.number }
            }
            if case .readings(let readings) = try await loopRequest(key, .readings(since: nil)) { record.readings = readings }
            // As many entries as were shown, newest first: older pages read before are read again,
            // so an entry deleted or pinned there changes too.
            let shown = max(Self.loopJournalLimit, record.journal.count)
            var entries: [LoopJournalEntry] = []
            var page = LoopJournalPage(entries: [], hasMore: true)
            while page.hasMore, entries.count < shown {
                let last = entries.last
                guard case .journal(let next) = try await loopRequest(key, .journal(before: last?.at, limit: Self.loopJournalLimit,
                                                                                    kind: nil, beforeID: last?.id)) else { break }
                page = next
                entries += next.entries
                if next.entries.isEmpty { break }
            }
            record.journal = entries
            record.journalHasMore = page.hasMore
            record.problem = page.problem
        } catch {
            record.problem = Self.loopProblem(error)
        }
        if loopRecords[key] != record { loopRecords[key] = record }
    }

    /// Show older entries: the journal's next page, from the last entry shown (its time and id, so
    /// entries written in the same instant are never skipped).
    func loadOlderJournal(_ key: AutomationKey) async {
        guard loopsEnabled, var record = loopRecords[key], record.journalHasMore, let last = record.journal.last else { return }
        do {
            guard case .journal(let page) = try await loopRequest(key, .journal(before: last.at, limit: Self.loopJournalLimit,
                                                                                kind: nil, beforeID: last.id)) else { return }
            let known = Set(record.journal.map(\.id))
            record.journal += page.entries.filter { !known.contains($0.id) }
            record.journalHasMore = page.hasMore && !page.entries.isEmpty
        } catch {
            record.problem = Self.loopProblem(error)
        }
        if loopRecords[key] != record { loopRecords[key] = record }
    }

    /// This Mac's digest: one request names any of its loops; with none there is nothing to digest.
    func loadLoopDigest() async {
        guard let key = goalLoopKeys.first(where: { $0.host == PageHost.localID }) else {
            if loopDigest != nil { loopDigest = nil }
            return
        }
        guard case .digest(let digest)? = try? await loopRequest(key, .digest(day: nil)) else { return }
        if loopDigest != digest { loopDigest = digest }
    }

    /// The background host said what changed: a named automation is a loop's cycle or journal,
    /// read alone; anything else reads every automation's status and runs (and loops) again.
    func localAutomationsChanged(_ automationID: AutomationID?, cycleID: UUID?) {
        guard let automationID else {
            refreshAutomationTriggers()
            return
        }
        guard loopsEnabled else { return }
        Task { await loadLoop(AutomationKey(host: PageHost.localID, automation: automationID)) }
    }

    /// What a loop request's failure says. A damaged file's message names the file and the fix.
    static func loopProblem(_ error: Error) -> String {
        if case RemoteHostClientError.rejected(_, let message) = error { return message }
        return String(describing: error)
    }

    // MARK: Controls

    /// Answers a waiting Pick with an option or your own words, fenced by the cycle's revision. A
    /// cycle that moved on is read again and the refusal says so.
    func pickLoopOption(_ key: AutomationKey, cycle: LoopCycle, optionID: String?, text: String?) async throws {
        try await loopControl(key, .pick(cycleID: cycle.id, revision: cycle.revision, optionID: optionID, text: text))
    }

    /// Sends one control for a loop, then reads it again. Throws what the host said, worded for a sheet.
    func loopControl(_ key: AutomationKey, _ request: RemoteAutomationRequest) async throws {
        defer { Task { await loadLoop(key) } }
        do {
            _ = try await loopRequest(key, request)
        } catch RemoteHostClientError.rejected(RemoteAutomationRequest.staleRevisionCode, _) {
            throw AgentStartFailure(message: "The cycle moved on while you looked. It shows where it stands now.")
        } catch {
            throw AgentStartFailure(message: AutomationsModel.failureText(request, error))
        }
    }

    /// A control from a page (Explore, Dismiss, Retry step, Stop cycle, journal edits, Read now): a
    /// refusal shows the failed-action dialog.
    func performLoopControl(_ key: AutomationKey, _ request: RemoteAutomationRequest) {
        Task { @MainActor in
            do { try await loopControl(key, request) } catch { remoteActionError = String(describing: error) }
        }
    }

    /// Opens a loop's page on its cycle.
    func openLoop(_ key: AutomationKey, tab: LoopPageTab = .cycle) {
        automationsPageSelection = key
        loopPage = key
        loopPageTab = tab
        openDestination(.automations)
    }

    /// Opens the loop's page with its Pick sheet.
    func openLoopPick(_ key: AutomationKey) {
        openLoop(key)
        loopPickRequest = key
    }
}
