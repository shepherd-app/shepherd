import CoreGraphics
import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Owned by SessionServer's queue. Only registrations persist; deliveries are best-effort,
/// bounded, never retried or replayed. An alert that waits for the Mac to go idle is held in memory,
/// one a thread. The injected transport returns a cancellation closure.
final class PushNotifications: @unchecked Sendable {
    typealias Transport = (URLRequest, @escaping @Sendable (Int?) -> Void) -> (() -> Void)
    enum Kind: String, Codable { case done, error, needsAnswer }
    private struct Event: Encodable {
        /// A question's names it (`NotificationAnswer.eventID`); any other is random. The relay sends it on to the phone.
        var eventID = UUID()
        let agentID: AgentID
        var kind: Kind
        let title: String?
        let preview: String?
        // The relay's newer fields: the stack (APNs thread-id), the kind line, how loud
        // (passive finished work waits for the Scheduled Summary) and its rank in the summary.
        var group: String?
        var subtitle: String?
        var level: String?
        var relevance: Double?
        /// The long-press preview's data (shepherd-landing#4); a relay without it hears the rest.
        var detail: PushDetail?
        /// The same event for a relay at `level`: one without `detail` drops it, and the oldest
        /// hears only the basic fields.
        func shaped(for level: Relay) -> Event {
            var event = self
            if level != .detail { event.detail = nil }
            if level == .legacy {
                (event.group, event.subtitle, event.level, event.relevance) = (nil, nil, nil, nil)
            }
            return event
        }
    }
    /// What the relay accepts, newest first: an older one answers 400 to fields it doesn't know.
    enum Relay: Int, Comparable, CaseIterable {
        case detail, rich, legacy
        static func < (a: Relay, b: Relay) -> Bool { a.rawValue < b.rawValue }
    }
    private struct Delivery {
        let registrationID: String
        let cancel: () -> Void
    }
    /// A thread, or a loop by its automation, holds one alert, its newest. A loop's waiting pick is apart from its
    /// news, so a digest never takes its place.
    private struct HeldKey: Hashable {
        let id: AgentID
        let isPick: Bool
    }
    /// An alert for phones that hear it only once the Mac is idle.
    private struct Held {
        let event: Event
        let topic: RemotePushPreferences.Topic
        var registrationIDs: Set<String>
        let heldAt: Date
        /// An unanswered question stays news after the Mac was used again; finished work had its banner there.
        let keepsThroughUse: Bool
        /// False once there is nothing left to say.
        let isNews: () -> Bool
    }
    /// Disk-only metadata. Keep the old keys flat; missing metadata decodes as nil.
    struct Registration: Codable, Equatable {
        var id: String
        let sendToken: String
        let preferences: RemotePushPreferences?
        let deviceID: UUID?
        var ownerlessFirstSeen: Date?
    }
    private static let ownerlessLifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let fileLimit = 32_768
    private static let registrationLimit = 16
    private static let deviceLimit = 2
    private let file: URL
    private let queue: DispatchQueue
    /// Keep the last readable bytes separate from in-memory unregisters that haven't reached disk.
    private var diskBytes: Data?
    private var storageDamaged = false
    private(set) var registrations: [String: Registration] = [:]
    private var deliveries: [UUID: Delivery] = [:]
    private var held: [HeldKey: Held] = [:]
    /// Names the one live hold timer.
    private var holdTimer = 0
    private var window = Date.distantPast
    private var eventCount = 0
    /// The newest shape the relay took; a 400 to a thread's push steps down one shape, and from then on that's all it gets.
    /// ponytail: remembered until the host restarts, so a relay upgrade is picked up on the next launch.
    private(set) var relay = Relay.detail
    var transport: Transport
    /// How long a delivery may hang before its request is cancelled (tests shorten it).
    var deliveryBound: TimeInterval = 10
    /// The thread on screen on this Mac (`focusThread`); it sends no pushes until the Mac is idle.
    var focused: AgentID?
    /// Whether the person muted this thread's pushes (`Agent.pushMuted`); set by the server.
    var muted: (AgentID) -> Bool = { _ in false }
    /// Called as a thread's alert is held; the returned check says at send time whether it still has news.
    var watch: (AgentID, RemotePushPreferences.Topic) -> () -> Bool = { _, _ in { true } }
    /// Called as a loop's pick is held; the returned check says at send time whether the loop still waits on it.
    var pickWaits: (AutomationID) -> () -> Bool = { _ in { true } }
    /// Consult pairing state even after restart or when an older copy of the file is restored.
    var canDeliverToDevice: (UUID) -> Bool = { _ in true }
    var isDeviceRevoked: (UUID) -> Bool = { _ in false }
    var now: () -> Date
    /// Seconds since the person last touched this Mac, for away-only phones.
    var idleSeconds: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    init(file: URL, queue: DispatchQueue, now: @escaping () -> Date = Date.init) {
        self.file = file
        self.queue = queue
        self.now = now
        transport = { request, finished in
            let task = PushHTTP.session.dataTask(with: request) { _, response, _ in
                finished((response as? HTTPURLResponse)?.statusCode)
            }
            task.resume()
            return { task.cancel() }
        }
        _ = try? refreshRegistrations()
    }

    func load() {
        try? refreshAndExpire() // Read and save failures are logged at their source.
    }

    private static func validToken(_ token: String) -> Bool {
        token.utf8.count == 64
            && token.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    // A nil caller is the local owner. A paired device can adopt an unowned legacy row.
    func register(_ registration: RemotePushRegistration, deviceID: UUID? = nil) throws {
        guard let id = UUID(uuidString: registration.id)?.uuidString,
              Self.validToken(registration.sendToken) else { throw Failure.invalid }
        try pruneRevoked(replacing: refreshRegistrations())
        let now = now()
        var next = expiringOwnerless(at: now)
        let current = next[id]
        let foreign = deviceID != nil && current?.deviceID != nil && current?.deviceID != deviceID
        guard (current != nil && !foreign) || next.count < Self.registrationLimit else { throw Failure.full }
        if let deviceID, current?.deviceID != deviceID {
            guard next.values.filter({ $0.deviceID == deviceID }).count < Self.deviceLimit else { throw Failure.full }
        }
        // A foreign ID gets the reply for a new ID at the same capacity, without changing the row.
        guard !foreign else { return }
        let owner = deviceID ?? current?.deviceID
        next[id] = Registration(id: id, sendToken: registration.sendToken, preferences: registration.preferences,
                                deviceID: owner, ownerlessFirstSeen: owner == nil ? current?.ownerlessFirstSeen ?? now : nil)
        // Save expiry and registration together. A refused request must not stamp the file.
        try saveWithExpiry(next, replacing: diskBytes)
        cancel(id)
    }

    func unregister(_ rawID: String, deviceID: UUID? = nil, matching expired: Registration? = nil) throws {
        guard let id = UUID(uuidString: rawID)?.uuidString else { throw Failure.invalid }
        let original = try refreshRegistrations()
        guard expired == nil || registrations[id] == expired else { return }
        // An unknown ID still goes through the normal write, including normalization of legacy rows.
        let foreign = deviceID != nil && registrations[id]?.deviceID != nil && registrations[id]?.deviceID != deviceID
        try remove(foreign ? [] : [id], replacing: original)
    }

    func pruneRevokedDevices() {
        do { try pruneRevoked(replacing: refreshRegistrations()) }
        catch { ShepherdLog.warning("Could not remove push registrations for a revoked device: \(error.localizedDescription)") }
    }

    private func pruneRevoked(replacing original: Data?) throws {
        let next = registrations.filter { $0.value.deviceID.map(isDeviceRevoked) != true }
        guard next.count != registrations.count else { return }
        for id in registrations.keys where next[id] == nil { cancel(id) }
        // Delivery already checks pairing. Keep the rows visible to pruning until the save succeeds.
        try persist(next, replacing: original)
        registrations = next
    }

    private func remove(_ ids: [String], replacing original: Data?) throws {
        // After a healthy read, revoke in memory even if the save fails.
        for id in ids {
            cancel(id)
            registrations.removeValue(forKey: id)
        }
        try persist(registrations, replacing: original)
    }

    /// Only run expiry after a healthy read. Keep expiry in memory even if the save fails.
    private func refreshAndExpire() throws {
        let original = try refreshRegistrations()
        let now = now()
        let next = expiringOwnerless(at: now)
        guard next != registrations else { return }
        cancelExpired(keeping: next)
        registrations = next
        do { try persist(next, replacing: original) }
        catch {
            guard !storageDamaged else { throw error } // The reader already reported the damage.
            ShepherdLog.warning("Could not update ownerless push registrations: \(error.localizedDescription)")
            // If the save's re-read found a replacement file, expire its rows instead of restoring the old ones.
            if diskBytes != original {
                let current = expiringOwnerless(at: now)
                cancelExpired(keeping: current)
                registrations = current
            }
        }
    }

    private func expiringOwnerless(at now: Date) -> [String: Registration] {
        var next = registrations
        for (id, var row) in registrations where row.deviceID == nil {
            if let firstSeen = row.ownerlessFirstSeen {
                if now.timeIntervalSince(firstSeen) >= Self.ownerlessLifetime {
                    next.removeValue(forKey: id)
                }
            } else {
                row.ownerlessFirstSeen = now
                next[id] = row
            }
        }
        return next
    }

    private func saveWithExpiry(_ next: [String: Registration], replacing original: Data?) throws {
        cancelExpired(keeping: next)
        try persist(next, replacing: original)
        registrations = next
    }

    private func cancelExpired(keeping next: [String: Registration]) {
        for id in registrations.keys where next[id] == nil { cancel(id) }
    }

    private func refreshRegistrations() throws -> Data? {
        do {
            try readRegistrations()
            storageDamaged = false
            return diskBytes
        } catch {
            let problem = Failure.damaged(file.path)
            if !storageDamaged {
                ShepherdLog.warning(problem.localizedDescription)
                stop()
            }
            storageDamaged = true
            throw problem
        }
    }

    private func readRegistrations() throws {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            if diskBytes != nil {
                registrations.removeAll()
                stop()
            }
            diskBytes = nil
            return
        }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= Self.fileLimit else { throw CocoaError(.fileReadCorruptFile) }
        let data = try handle.read(upToCount: Self.fileLimit + 1) ?? Data()
        guard data.count <= Self.fileLimit else { throw CocoaError(.fileReadCorruptFile) }
        if data != diskBytes || storageDamaged {
            switch PersistedFile<[Registration]>.decode(data, validate: { saved in
                guard saved.count <= Self.registrationLimit,
                      saved.allSatisfy({ UUID(uuidString: $0.id) != nil && Self.validToken($0.sendToken) }) else { throw Failure.invalid }
            }) {
            case .loaded(let saved):
                var next: [String: Registration] = [:]
                let now = now()
                for var registration in saved {
                    registration.id = UUID(uuidString: registration.id)!.uuidString
                    // A rewrite must never silently drop a row with a colliding ID.
                    guard next[registration.id] == nil else { throw Failure.invalid }
                    if registration.deviceID == nil, let firstSeen = registration.ownerlessFirstSeen, firstSeen > now {
                        registration.ownerlessFirstSeen = now
                    }
                    next[registration.id] = registration
                }
                for (id, old) in registrations where next[id] != old { cancel(id) }
                registrations = next
                diskBytes = data
            case .damaged(_, let error): throw error
            case .missing: throw CocoaError(.fileReadUnknown) // A supplied body cannot be missing.
            }
        }
        if info.st_mode & 0o7777 != 0o600 { _ = fchmod(fd, 0o600) }
    }

    private func persist(_ next: [String: Registration], replacing original: Data?) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".push-registrations-\(UUID().uuidString)")
        let bytes = try JSONEncoder().encode(Array(next.values))
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = unlink(staged.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.close()
        // Recheck after staging. An exclusive first write cannot clobber a late arrival.
        // An external editor can still race replacement of an existing file after this check.
        guard try refreshRegistrations() == original else { throw Failure.changed }
        guard renamex_np(staged.path, file.path, original == nil ? UInt32(RENAME_EXCL) : 0) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        diskBytes = bytes
    }

    private func cancel(_ id: String) {
        for (key, delivery) in deliveries where delivery.registrationID == id {
            delivery.cancel()
            deliveries.removeValue(forKey: key)
        }
    }

    func stop() {
        held.removeAll()
        holdTimer += 1
        for delivery in deliveries.values { delivery.cancel() }
        deliveries.removeAll()
    }

    /// Best-effort credential redaction, not a guarantee that arbitrary prose contains no secrets.
    static func notificationText(_ text: String?, limit: Int) -> String? {
        guard let text, text.utf8.count <= 1_048_576 else { return nil }
        // Remove invisible controls before matching so they cannot split a credential marker.
        let visible = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }))
        var clean = visible
        for pattern in secretPatterns {
            clean = pattern.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "[redacted]")
        }
        clean = NativeRedaction.projectData(clean)
        clean = clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !clean.isEmpty else { return nil }
        return String(String.UnicodeScalarView(clean.unicodeScalars.prefix(limit)))
    }

    private static let secretPatterns = [
        #"(?s)-----BEGIN [A-Z0-9 ]+-----.*?(?:-----END [A-Z0-9 ]+-----|$)"#,
        #"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9+/=._-]+"#,
        #"(?i)\b(?:password|passwd|secret|api[_-]?key|(?:access[_-]?|refresh[_-]?)?token|authorization|cookie|set-cookie)\b[\\\"']*\s*[:=]\s*(?:\"[^\"]*\"|'[^']*'|[^\s,;}]+)"#,
        #"\b(?:gh[pousr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+|xox[baprs]-[A-Za-z0-9-]+|(?:AKIA|ASIA)[A-Z0-9]{16}|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)"#,
        #"(?i)\b[a-z][a-z0-9+.-]*://[^\s/@]+:[^\s/@]+@"#
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Which Send me switch an alert of `kind` answers to, when the caller names none.
    static func topic(_ kind: Kind) -> RemotePushPreferences.Topic {
        switch kind {
        case .needsAnswer: .questions
        case .error: .failures
        case .done: .finished
        }
    }

    /// Loudness and Scheduled Summary rank by kind: a question outranks a failure outranks finished work.
    static func presentation(_ kind: Kind) -> (level: String, relevance: Double) {
        switch kind {
        case .needsAnswer: ("active", 0.8)
        case .error: ("active", 0.6)
        case .done: ("passive", 0.2)
        }
    }

    private func canDeliver(to registration: Registration) -> Bool {
        registration.deviceID.map(canDeliverToDevice) ?? true
    }

    /// `group` stacks the alert with its thread's others; `subtitle` names the kind. `tracksThread` is false
    /// when `agentID` stands for something that is no thread (a loop, a run that never started). `pickWaits` is
    /// set for a loop's pick, a question too: whether it still waits.
    func send(agentID: AgentID, kind: Kind, title: String? = nil, preview: String? = nil,
              group: String? = nil, subtitle: String? = nil,
              topic: RemotePushPreferences.Topic? = nil, detail: PushDetail? = nil, eventID: UUID = UUID(),
              tracksThread: Bool = true, pickWaits: (() -> Bool)? = nil) {
        let key = HeldKey(id: agentID, isPick: pickWaits != nil)
        let topic = topic ?? Self.topic(kind)
        let skip = { (why: String) in ShepherdLog.push("push \(kind.rawValue) for \(agentID.rawValue) skipped: \(why)") }
        do { try refreshAndExpire() }
        catch { return skip("push registrations unavailable") }
        guard !registrations.isEmpty else { return skip("no phone registered") }
        let eligible = registrations.values.filter { canDeliver(to: $0) }
        guard !eligible.isEmpty else { return skip("all registrations skipped because their devices are not paired") }
        let allowing = eligible.filter { $0.preferences?.allows(topic) ?? true }
        held.removeValue(forKey: key) // The thread's newest alert replaces a held one.
        guard !allowing.isEmpty else { return skip("no phone wants \(topic.rawValue) (\(registrations.count) registered)") }
        guard !muted(agentID) else { return skip("the thread is muted") }
        let idle = idleSeconds()
        let away = idle >= RemotePushPreferences.awayAfter
        // Until the Mac is idle, away-only phones wait, and every phone does for the thread on screen.
        let waits = { (registration: Registration) in
            !away && (agentID == self.focused || registration.preferences?.awayOnly == true)
        }
        let waiting = allowing.filter(waits)
        let now = now()
        let wanted = allowing.filter { !waits($0) }
        let (level, relevance) = Self.presentation(kind)
        let detail = detail?.mapText { Self.notificationText($0, limit: 240) ?? "" }
        let event = Event(eventID: eventID, agentID: agentID, kind: kind,
            title: Self.notificationText(title, limit: 100), preview: Self.notificationText(preview, limit: NotificationAnswer.wordsLimit),
            group: group ?? "thread:\(agentID.rawValue)", subtitle: Self.notificationText(subtitle, limit: 60),
            level: level, relevance: relevance,
            detail: detail == PushDetail() ? nil : detail)
        if !waiting.isEmpty {
            held[key] = Held(event: event, topic: topic, registrationIDs: Set(waiting.map(\.id)), heldAt: now,
                                 keepsThroughUse: pickWaits != nil || (tracksThread && topic == .questions),
                                 isNews: pickWaits ?? (tracksThread ? watch(agentID, topic) : { true }))
            armHold(after: RemotePushPreferences.awayAfter - idle)
            ShepherdLog.push("push \(kind.rawValue) for \(agentID.rawValue) held for \(waiting.count) phones (Mac idle \(Int(idle))s)")
        }
        guard !wanted.isEmpty else { return }
        guard spendBudget(at: now) else { return skip("over 30 a minute") }
        deliver(event, to: wanted)
    }

    private func spendBudget(at now: Date) -> Bool {
        if now.timeIntervalSince(window) >= 60 { window = now; eventCount = 0 }
        guard eventCount < 30 else { return false }
        eventCount += 1
        return true
    }

    /// Posts `event` to as many of `phones` as there is room for, returning their ids.
    @discardableResult
    private func deliver(_ event: Event, to phones: [Registration]) -> [String] {
        // Each shape this relay may take, newest first, without repeats; a detail that would
        // overflow the relay's 2048-byte body is left out rather than cut.
        // Sorted keys: JSONEncoder's key order can differ between two encodes, and the byte compare dedupes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var bodies: [(Relay, Data)] = []
        for level in Relay.allCases where level >= relay {
            guard let body = try? encoder.encode(event.shaped(for: level)) else { return [] }
            if bodies.last?.1 != body, level != .detail || body.count <= 2048 { bodies.append((level, body)) }
        }
        let name = "push \(event.kind.rawValue) for \(event.agentID.rawValue)"
        guard !bodies.isEmpty else {
            ShepherdLog.push("\(name) skipped: no body fits the relay")
            return []
        }
        // No pending queue: overload drops deliveries rather than growing memory or replaying later.
        var posted: [String] = []
        for registration in phones where deliveries.count < 16 {
            // Every relay with stacks takes a thread's; a loop's or an automation's may be refused for its name alone.
            post(bodies[...], to: registration, learns: event.group?.hasPrefix("thread:") == true)
            posted.append(registration.id)
        }
        ShepherdLog.push("\(name) posted to \(posted.count) of \(phones.count) phones")
        return posted
    }

    private func armHold(after delay: TimeInterval) {
        holdTimer += 1
        let timer = holdTimer
        queue.asyncAfter(deadline: .now() + max(delay, 1)) { [weak self] in
            guard let self, self.holdTimer == timer else { return }
            self.flushHeld()
        }
    }

    /// Sends what is held once the Mac has been idle long enough, and drops what stopped being news.
    func flushHeld() {
        let idle = idleSeconds()
        let now = now()
        // Idle for less than an alert's age means the Mac was used after it.
        held = held.filter { key, item in
            !muted(key.id) && (item.keepsThroughUse || idle >= now.timeIntervalSince(item.heldAt) - 1) && item.isNews()
        }
        guard !held.isEmpty else { return }
        guard idle >= RemotePushPreferences.awayAfter else {
            return armHold(after: RemotePushPreferences.awayAfter - idle)
        }
        do { try refreshAndExpire() }
        catch { return }
        for (key, item) in held.sorted(by: { $0.value.heldAt < $1.value.heldAt }) {
            let phones = item.registrationIDs.compactMap { registrations[$0] }
                .filter { canDeliver(to: $0) && $0.preferences?.allows(item.topic) ?? true }
            guard !phones.isEmpty else {
                held.removeValue(forKey: key)
                continue
            }
            // Several holds come due together: the rest wait for room rather than being dropped.
            guard deliveries.count < 16, spendBudget(at: now) else { return armHold(after: deliveryBound) }
            let posted = deliver(item.event, to: phones)
            let left = Set(phones.map(\.id)).subtracting(posted)
            held[key]?.registrationIDs = left
            if left.isEmpty || posted.isEmpty { held.removeValue(forKey: key) }
        }
        if !held.isEmpty { armHold(after: deliveryBound) }
    }

    /// A Goal loop's alert. It names (and opens) the loop, as an automation's failed run does, and
    /// stacks with the loop's others. The relay knows only the thread kinds, so each loop kind goes
    /// as the closest one: a waiting pick asks, a slip or guardrail is a failure, the rest are
    /// finished work that waits for the Scheduled Summary.
    func sendLoop(_ automationID: AutomationID, kind: AutomationNotifyKind, title: String, preview: String) {
        guard let id = UUID(uuidString: automationID.rawValue) else { return }
        let (push, subtitle): (Kind, String) = switch kind {
        case .pick: (.needsAnswer, "Pick waits on you")
        case .goalSlipped: (.error, "Goal slipped")
        case .guardrail: (.error, "Loop stopped")
        case .goalMet: (.done, "Goal met")
        case .prOpened: (.done, "PR opened")
        case .digest: (.done, "Daily digest")
        }
        send(agentID: AgentID(rawValue: id.uuidString.lowercased()), kind: push, title: title, preview: preview,
             group: kind == .digest ? "loops:digest" : "automation:\(automationID.rawValue)", subtitle: subtitle,
             tracksThread: false, pickWaits: kind == .pick ? pickWaits(automationID) : nil)
    }

    /// One delivery of `bodies.first`; the rest are the same event in older relays' shapes, each sent once
    /// if the one before is refused. `learns`: a refusal says which shape the relay takes from then on.
    private func post(_ bodies: ArraySlice<(Relay, Data)>, to registration: Registration, learns: Bool) {
        guard let body = bodies.first?.1 else { return }
        let id = UUID()
        var request = URLRequest(url: URL(string: "https://api.useshepherd.app/api/push/registrations/\(registration.id)/events")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(registration.sendToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let cancel = transport(request) { [weak self] status in
            guard let self else { return }
            ShepherdLog.push("push relay answered \(status.map(String.init) ?? "no response") (\(bodies.first?.0 ?? .legacy) shape)")
            self.queue.async {
                guard self.deliveries.removeValue(forKey: id) != nil else { return }
                // The relay validates before it claims the event id, so the same event may go again.
                if status == 400, let older = bodies.dropFirst().first {
                    do { try self.refreshAndExpire() }
                    catch { return }
                    guard self.registrations[registration.id] == registration, self.canDeliver(to: registration) else { return }
                    if learns { self.relay = max(self.relay, older.0) }
                    self.post(bodies.dropFirst(), to: registration, learns: learns)
                    return
                }
                guard status == 401 || status == 410 else { return }
                // A revoked relay credential must not permanently consume a host slot.
                // Never remove a replacement credential because an old request finished late.
                try? self.unregister(registration.id, matching: registration)
            }
        }
        deliveries[id] = Delivery(registrationID: registration.id, cancel: cancel)
        queue.asyncAfter(deadline: .now() + deliveryBound) { [weak self] in
            self?.deliveries.removeValue(forKey: id)?.cancel()
        }
    }

    enum Failure: LocalizedError {
        case invalid, full, changed, damaged(String)

        var errorDescription: String? {
            guard case .damaged(let path) = self else { return nil }
            return "Push registrations could not be read at \(path) on the host. Fix access or restore a known-good backup there. To start with no registrations, move or delete the file. Then retry registration or reconnect to the host."
        }
    }
}

final class PushHTTP: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: PushHTTP(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
