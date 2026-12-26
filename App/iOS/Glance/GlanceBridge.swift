import ActivityKit
import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import WidgetKit

/// Publishes every host's work to the glance surfaces:
/// the widgets' snapshot, the Watch Live Activity and any thread being followed. It reads Home's
/// feed while the app is in front and stops when it leaves; what it published last then goes
/// stale on its own (`SHGlance.staleAfter`), so no surface shows a frozen running mark as live.
/// It also runs the surfaces' buttons (`GlanceActions`) and their links.
@MainActor
final class GlanceBridge {
    private let hosts: MobileHosts
    private let windows: MobileWindows
    private let feed: HomeFeed
    /// What the surfaces were last written, and the newer glance waiting its turn.
    private var pacer: SHGlancePacer
    private var glance: SHGlance? { pacer.published }
    /// Home's model as the held glance was made, for the followed threads when it is written.
    private var heldModel: FleetModel?
    private var trailing: Task<Void, Never>?
    /// One activity update at a time; the newest glance to show waits its turn.
    private var syncing: Task<Void, Never>?
    private var nextSync: (glance: SHGlance, model: FleetModel)?
    private var poll: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    /// The person swiped the Watch away: it stays gone until nothing runs.
    private var watchDismissed = false
    /// A forced publish waits for the hosts to settle (back in front, a heartbeat): what the
    /// surfaces show must be marked fresh even when nothing in it changed.
    private var forcePending = false
    /// The count the Needs you control was last told to read; nil reloads it whatever the count.
    private var controlCount: Int?

    /// While in front, the snapshot is republished this often so its stale time moves on.
    static let heartbeatInterval: Duration = .seconds(60)
    /// The longest a running thread's new command waits to reach the surfaces (`SHGlancePacer`).
    static let progressInterval: Duration = .seconds(10)
    /// How long a Watch with nothing left running stays on the Lock Screen.
    static let quietLinger: TimeInterval = 15 * 60

    init(hosts: MobileHosts, windows: MobileWindows) {
        self.hosts = hosts
        self.windows = windows
        feed = HomeFeed.of(hosts)
        pacer = SHGlancePacer(published: GlanceStore.read())
        GlanceActions.handler = { [weak self] command in
            guard let self else { throw GlanceFailure("Open Shepherd and try again.") }
            try await self.perform(command)
        }
        hosts.onForegroundChanged = { [weak self] active in self?.setForeground(active) }
        for activity in Activity<WatchActivity>.activities { watchDismissal(activity) }
        track()
    }

    // MARK: Publishing

    private func setForeground(_ active: Bool) {
        poll?.cancel()
        heartbeat?.cancel()
        poll = nil
        heartbeat = nil
        guard active else {
            // What was waiting its turn is the newest there will be. Home's model is about to empty, so it is not derived again.
            release()
            return
        }
        controlCount = nil
        // Home's feed reads the threads that run or wait only while someone watches it.
        poll = Task { [feed] in await feed.watch(.glance) }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                self?.publish(force: true)
            }
        }
        publish(force: true)
    }

    private func track() {
        withObservationTracking {
            _ = feed.model
            // Opening a failed thread takes it off the surfaces.
            _ = SidebarThreads.of(hosts).state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        publish(force: false)
    }

    /// Writes the snapshot and updates the activities, when something changed or `force`. Only
    /// in front: in the background the hosts are disconnected and Home's model is empty, which
    /// is not news.
    private func publish(force: Bool) {
        guard hosts.foreground else { return }
        if force { forcePending = true }
        // A host still connecting (the app just came to the front, or just launched) is no news:
        // its threads would read as gone and end the Watch.
        let model = feed.model
        guard !model.hosts.contains(where: { $0.phase == .connecting || $0.phase == .disconnected }) else { return }
        let seen = SidebarThreads.of(hosts).state
        let next = Self.glance(model, seen: seen.failureSeen, now: Date())
        let step = pacer.offer(next, force: forcePending)
        forcePending = false
        switch step {
        case .publish:
            cancelTrailing()
            write(next)
            sync(next, model: model)
        case .hold:
            heldModel = model
            guard trailing == nil else { return }
            trailing = Task { [weak self] in
                try? await Task.sleep(for: Self.progressInterval)
                guard !Task.isCancelled else { return }
                self?.release()
            }
        case .nothing:
            break
        }
    }

    /// Writes the glance held for its turn, if any.
    private func release() {
        let model = heldModel
        cancelTrailing()
        guard let next = pacer.release(), let model else { return }
        write(next)
        sync(next, model: model)
    }

    private func cancelTrailing() {
        trailing?.cancel()
        trailing = nil
        heldModel = nil
    }

    /// Shows `glance` on the activities after any update under way, so an older one never lands last.
    private func sync(_ glance: SHGlance, model: FleetModel) {
        nextSync = (glance, model)
        guard syncing == nil else { return }
        syncing = Task { [weak self] in
            while let self, let next = self.nextSync {
                self.nextSync = nil
                await self.syncActivities(next.glance, model: next.model)
            }
            self?.syncing = nil
        }
    }

    private func write(_ next: SHGlance) {
        GlanceStore.write(next)
        WidgetCenter.shared.reloadAllTimelines()
        // A widget reload leaves controls as they were, and this one draws only the count.
        let count = next.needsYou.count
        guard count != controlCount else { return }
        controlCount = count
        ControlCenter.shared.reloadControls(ofKind: GlanceStore.needsYouControlKind)
    }

    private func syncWatch(_ everything: SHGlance) async {
        let glance = everything.finished(after: Date().addingTimeInterval(-Self.quietLinger))
        let stale = glance.updated.addingTimeInterval(SHGlance.staleAfter)
        let content = ActivityContent(state: glance.forActivity(), staleDate: stale,
                                      relevanceScore: glance.count(.needsYou) > 0 ? 100 : 50)
        let watches = Activity<WatchActivity>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        if glance.isQuiet {
            watchDismissed = false
            for watch in watches { await watch.end(content, dismissalPolicy: .after(Date().addingTimeInterval(Self.quietLinger))) }
        } else if let watch = watches.first {
            await watch.update(content)
            // One Watch: any other (a launch before this one started its own) goes.
            for extra in watches.dropFirst() { await extra.end(nil, dismissalPolicy: .immediate) }
        } else if !watchDismissed, hosts.foreground, ActivityAuthorizationInfo().areActivitiesEnabled,
                  let watch = try? Activity.request(attributes: WatchActivity(), content: content) {
            watchDismissal(watch)
        }
    }

    private func syncActivities(_ glance: SHGlance, model: FleetModel) async {
        await syncWatch(glance)
        let stale = glance.updated.addingTimeInterval(SHGlance.staleAfter)
        for follow in Activity<FollowActivity>.activities where follow.activityState == .active || follow.activityState == .stale {
            guard let item = followed(follow.attributes.item, in: model) else {
                await follow.end(nil, dismissalPolicy: .immediate)
                continue
            }
            // An offline Mac's row is only what it last said: left as last sent, its stale date passes and the activity says so.
            if Self.offline(follow.attributes.item, in: model) { continue }
            let one = ActivityContent(state: SHGlance(items: [item], hosts: glance.hosts, updated: glance.updated).forActivity(kept: 1),
                                      staleDate: stale)
            if item.state == .done || item.state == .failed {
                await follow.end(one, dismissalPolicy: .default)
            } else {
                await follow.update(one)
            }
        }
    }

    /// Notices the person swiping the Watch away while work still runs.
    private func watchDismissal(_ activity: Activity<WatchActivity>) {
        Task { [weak self] in
            for await state in activity.activityStateUpdates where state == .dismissed {
                guard let self, self.glance?.isQuiet == false else { continue }
                self.watchDismissed = true
            }
        }
    }

    // MARK: Follow

    func isFollowing(_ ref: AgentRef) -> Bool {
        Activity<FollowActivity>.activities.contains {
            $0.attributes.item == Self.id(ref) && ($0.activityState == .active || $0.activityState == .stale)
        }
    }

    /// Puts one thread on the Lock Screen; local updates arrive only while Shepherd is open.
    func follow(_ ref: AgentRef) throws {
        guard !isFollowing(ref) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            throw GlanceFailure("Live Activities are disabled. Enable them for Shepherd in Settings.")
        }
        guard !Self.offline(Self.id(ref), in: feed.model), let item = followed(Self.id(ref), in: feed.model) else {
            throw GlanceFailure("This thread isn't available to follow yet. Refresh Home and try again.")
        }
        let glance = SHGlance(items: [item], hosts: glance?.hosts ?? [], updated: Date())
        _ = try Activity.request(attributes: FollowActivity(item: item.id),
                                  content: ActivityContent(state: glance.forActivity(kept: 1),
                                                           staleDate: glance.updated.addingTimeInterval(SHGlance.staleAfter)))
    }

    func unfollow(_ ref: AgentRef) {
        let id = Self.id(ref)
        Task {
            for follow in Activity<FollowActivity>.activities where follow.attributes.item == id {
                await follow.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// The followed thread as Home last read it, whatever its state.
    private func followed(_ id: String, in model: FleetModel) -> SHGlance.Item? {
        if let asking = model.needsYou.first(where: { Self.id($0.ref) == id }) { return Self.item(asking) }
        return model.recents.first { Self.id($0.ref) == id }.map(Self.item)
    }

    /// Whether the thread's Mac is not connected, so its row is its last known state.
    static func offline(_ id: String, in model: FleetModel) -> Bool {
        model.recents.contains { Self.id($0.ref) == id && $0.offline }
    }

    // MARK: Buttons and links

    private func perform(_ command: GlanceCommand) async throws {
        switch command {
        case .answer(let host, let agent, let dialogID, let session, let option, let confirms):
            let answer: NativeDialogAnswer = confirms ? .confirm(value: option == "Yes") : .select(value: option)
            try await Self.answer(answer, dialogID: dialogID, session: session, host: host, agent: agent, hosts: hosts)
            if hosts.foreground { Task { await feed.refresh() } }
            await settle("\(host)/\(agent)", as: .running, dialogID: dialogID)
        case .stop(let host, let agent, let session):
            try await send(host: host, agent: agent, .abort(expectedSessionID: session.piSessionID, generation: session.generation,
                                                            operationID: UUID()))
            await settle("\(host)/\(agent)", as: .done)
        case .open(let url):
            guard let navigator = windows.open.first?.navigator else { throw GlanceFailure("Open Shepherd and try again.") }
            Self.open(url, navigator: navigator)
        }
    }

    /// Shows an accepted button on the card it was pressed on. In front, the next read does; behind, nothing
    /// publishes and Home's model may be empty, so the last glance and activities are edited in place. Awaited
    /// by the intent: the app may be suspended once it returns.
    private func settle(_ id: String, as state: SHGlance.State, dialogID: String? = nil) async {
        guard !hosts.foreground else { return }
        // An update still on its way is older than this.
        await syncing?.value
        let now = Date()
        if let last = GlanceStore.read() ?? glance {
            let next = last.settling(id, as: state, dialogID: dialogID, at: now)
            if next != last {
                pacer.wrote(next)
                write(next)
                await syncWatch(next)
            }
        }
        for follow in Activity<FollowActivity>.activities
        where follow.attributes.item == id && (follow.activityState == .active || follow.activityState == .stale) {
            let last = follow.content.state
            let next = last.settling(id, as: state, dialogID: dialogID, at: now)
            guard next != last else { continue }
            let content = ActivityContent(state: next, staleDate: follow.content.staleDate)
            if state == .done {
                await follow.end(content, dismissalPolicy: .default)
            } else {
                await follow.update(content)
            }
        }
    }

    /// Answers from a widget or a Live Activity, which may have been drawn before a question was known to belong in its thread.
    static func answer(_ answer: NativeDialogAnswer, dialogID: String, session: SHGlance.Session, host: String, agent: String,
                       hosts: MobileHosts) async throws {
        guard let id = UUID(uuidString: host) else { throw GlanceFailure("That host is no longer on this device.") }
        let agentID = AgentID(rawValue: agent)
        try await hosts.withClient(id) { client in
            guard case .snapshot(let thread) = try await client.nativeThread(agentID: agentID, request: .snapshot()) else {
                throw GlanceFailure("Open Shepherd to answer this one.")
            }
            do { try NotificationAnswer.checkConsent(dialog: dialogID, in: thread) }
            catch let refusal as NotificationAnswer.Refusal { throw GlanceFailure(refusal.message) }
            let result = try await client.nativeThread(agentID: agentID, request: .answer(
                expectedSessionID: session.piSessionID, generation: session.generation, operationID: UUID(), dialogID: dialogID, answer: answer))
            if case .failure(_, let message) = result { throw GlanceFailure(message) }
        }
    }

    /// Sends to the thread's own host (`MobileHosts.withClient`).
    private func send(host: String, agent: String, _ request: NativeThreadRequest) async throws {
        guard let id = UUID(uuidString: host) else { throw GlanceFailure("That host is no longer on this device.") }
        let result = try await hosts.withClient(id) { client in
            try await client.nativeThread(agentID: AgentID(rawValue: agent), request: request)
        }
        if case .failure(_, let message) = result { throw GlanceFailure(message) }
        if hosts.foreground { Task { await feed.refresh() } }
    }

    /// Opens what a `shepherd://` link names in `navigator`'s window. False for any other link.
    @discardableResult
    static func open(_ url: URL, navigator: MobileNavigator) -> Bool {
        switch GlanceLink(url) {
        case .thread(let host, let agent): navigator.open(.thread(AgentRef(host: host, agent: AgentID(rawValue: agent))))
        case .review(let host, let agent): navigator.open(.review(.changes(AgentRef(host: host, agent: AgentID(rawValue: agent)), file: nil)))
        case .needsYou: navigator.open(.home(.needsYou))
        case .newThread: NewThreadHooks.open(navigator: navigator)
        case nil: return false
        }
        return true
    }

    // MARK: From Home's model

    static func id(_ ref: FleetRef) -> String { "\(ref.host.uuidString)/\(ref.agent.rawValue)" }
    static func id(_ ref: AgentRef) -> String { "\(ref.host.uuidString)/\(ref.agent.rawValue)" }

    /// Every host's work as the glance surfaces draw it: what needs you, what failed or finished
    /// today, what runs (threads and automation runs), and which hosts this device reaches. A failure
    /// already `seen` is left out, so it no longer keeps a card up.
    static func glance(_ model: FleetModel, seen: (FleetRef) -> Bool, now: Date, calendar: Calendar = .current) -> SHGlance {
        var items = model.needsYou.map(item)
        var ids = Set(items.map(\.id))
        func today(_ date: Date?) -> Bool { date.map(calendar.isDateInToday) ?? false }
        for row in model.recents where !row.offline && !row.starting && row.design == nil && !ids.contains(id(row.ref)) {
            let item = item(row)
            if item.state == .failed && seen(row.ref) { continue }
            if item.state == .running || today(item.since) {
                items.append(item)
                ids.insert(item.id)
            }
        }
        for automation in model.automationsRunning where automation.runStatus == .working {
            guard let run = automation.run, !ids.contains(id(run)) else { continue }
            items.append(SHGlance.Item(host: run.host.uuidString, agent: run.agent.rawValue, title: automation.name,
                                       state: .running, hostName: automation.hostName, automation: automation.name))
        }
        return SHGlance(items: items, hosts: model.hosts.map { .init(name: $0.name, online: $0.phase.isConnected) }, updated: now)
    }

    static func item(_ attention: FleetAttention) -> SHGlance.Item {
        var options: [String] = []
        var confirms = false
        if attention.origin != .project {
            switch attention.reply {
            case .choose(let choices): options = choices
            case .confirm:
                options = ["Yes", "No"]
                confirms = true
            case .open: break
            }
        }
        let title: String = if case .automation(let name) = attention.origin { name } else { attention.thread }
        return SHGlance.Item(
            host: attention.ref.host.uuidString, agent: attention.ref.agent.rawValue, title: title, state: .needsYou,
            hostName: attention.hostName, since: attention.since.map(date), tag: attention.reason, question: attention.question,
            options: options, confirms: confirms, dialogID: attention.dialogID,
            session: attention.session.map { SHGlance.Session(piSessionID: $0.piSessionID, generation: $0.generation) })
    }

    static func item(_ row: FleetThreadRow) -> SHGlance.Item {
        // A followed thread whose harness is starting stays up, and says so where a running one names its command.
        let state: SHGlance.State = if row.starting { .running } else { switch row.status {
        case .working: .running
        case .blocked: .needsYou
        case .idle, .done: row.failed ? .failed : .done
        } }
        let since: Date? = switch row.clock {
        case .elapsed(let at): date(at)
        case .ago(let at): date(at)
        case nil: nil
        }
        let subagents = row.subagents + row.subagentsDone > 0
            ? SHGlance.Subagents(running: row.subagents - row.subagentsAsking, waiting: row.subagentsAsking, done: row.subagentsDone)
            : nil
        return SHGlance.Item(
            host: row.ref.host.uuidString, agent: row.ref.agent.rawValue, title: row.title, state: state, hostName: row.hostName,
            since: since, session: row.session.map { SHGlance.Session(piSessionID: $0.piSessionID, generation: $0.generation) },
            command: row.starting ? "Starting" : state == .running ? row.activity : nil, result: state == .running ? nil : row.result, subagents: subagents,
            changes: row.changes.map { SHGlance.Changes(files: $0.files, added: $0.added, removed: $0.removed) },
            queued: row.queued, goal: row.goal)
    }

    /// Milliseconds since 1970 as a date.
    private static func date(_ milliseconds: Double) -> Date { Date(timeIntervalSince1970: milliseconds / 1000) }
}

extension MobileHosts {
    /// Runs `body` on the host's own connection while the app is in front, else over one made for it, by the first of
    /// its routes that answers as the app connects, and closed after (a glance button, a notification action).
    /// `GlanceFailure` names why not.
    func withClient<T>(_ id: UUID, _ body: (RemoteHostClient) async throws -> T) async throws -> T {
        guard let mobile = host(id) else { throw GlanceFailure("That host is no longer on this device.") }
        if let connected = mobile.connectedClient { return try await body(connected) }
        guard let token = try token(for: id), !token.isEmpty else {
            throw GlanceFailure("Open Shepherd to reconnect to \(mobile.name).")
        }
        let expecting = expectedFleetID(mobile, token: token)
        let client: RemoteHostClient
        do {
            client = try await mobile.record.firstRoute { _, route in
                let client = RemoteHostClient()
                do {
                    _ = try await client.connect(host: route.host, port: route.port, token: token, clientName: "Shepherd iOS",
                                                 expectingHostID: expecting)
                    return client
                } catch {
                    client.disconnect()
                    throw error
                }
            }
        } catch {
            // A Mac that refused this device answered: trying later won't help.
            throw GlanceFailure(RemoteHostFailure(error).retries ? "\(mobile.name) is unreachable." : "Open Shepherd to reconnect to \(mobile.name).")
        }
        defer { client.disconnect() }
        return try await body(client)
    }
}
