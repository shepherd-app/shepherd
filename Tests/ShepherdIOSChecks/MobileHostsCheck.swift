import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// App/iOS/Hosts/MobileHosts.swift against real TCP listeners, with tokens in memory (never the
// Keychain) and a scratch preferences domain. Built and run by run.sh on macOS.
@main
struct MobileHostsCheck {
    @MainActor
    static func main() async throws {
        // A suite named by an absolute path is that plist, so nothing lands in ~/Library/Preferences.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-ios-check-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func scratchDefaults(_ name: String) -> UserDefaults {
            let suite = scratch.appendingPathComponent(name).path
            return UserDefaults(suiteName: suite)!
        }
        let defaults = scratchDefaults("defaults")

        // The first client's single host migrates as a record, without its token (there is no token shared by every client any more):
        // it says no token is saved, and its old key goes.
        defaults.set(Data(#"{"name":"Old Mac","host":"127.0.0.1","port":1}"#.utf8), forKey: MobileHosts.legacyKey)
        let tokens = HostTokens.memory()
        let migrated = MobileHosts(defaults: defaults, tokens: tokens)
        check(migrated.hosts.count == 1, "legacy host migrated")
        let legacy = migrated.hosts[0]
        check(legacy.record.name == "Old Mac" && legacy.record.address == "127.0.0.1" && legacy.record.port == 1, "legacy record kept")
        try check(tokens.read(legacy.id) == nil, "no token is moved")
        check(defaults.data(forKey: MobileHosts.legacyKey) == nil, "legacy key removed")
        check(MobileHosts(defaults: defaults, tokens: tokens).hosts.map(\.record) == [legacy.record], "migration is saved once")

        // A new host needs a token; records never carry one.
        let hosts = MobileHosts(defaults: defaults, tokens: tokens, pause: { _ in try await Task.sleep(for: .milliseconds(20)) })
        do {
            try hosts.add(RemoteHostEntry(name: "x", address: "127.0.0.1", port: "7433", token: nil))
            fatalError("a host without a token was added")
        } catch {}
        check(hosts.hosts.count == 1, "nothing added without a token")
        let old = hosts.host(legacy.id)!

        let server = try Listener()
        let space = Space(name: "space", path: "/tmp")
        let agent = Agent(name: "live agent", spaceID: space.id, tabID: TabID(), status: .working)
        let pushed = ShepherdState(spaces: [space], agents: [agent])
        let serving = Task.detached { server.serve(connections: 2, pushed: pushed) }

        let liveID = try hosts.add(RemoteHostEntry(name: " Studio ", address: "127.0.0.1", port: String(server.port), token: "test-token"))
        let saved = try JSONSerialization.jsonObject(with: defaults.data(forKey: MobileHosts.recordsKey)!) as! [[String: Any]]
        check(saved.count == 2 && saved.allSatisfy { Set($0.keys) == ["id", "name", "address", "port", "routes"] }, "records hold no token")
        try check(tokens.read(liveID) == "test-token", "token saved apart")
        let live = hosts.host(liveID)!
        check(live.name == "Studio" && live.phase == .disconnected, "nothing connects in the background")

        // Foreground: the live host connects and adopts pushed state; the other one fails.
        hosts.setForeground(true)
        try await waitUntil("live host connected with pushed state") { live.phase == .connected && live.state.agents == [agent] }
        check(live.session != nil && live.connectedClient != nil, "a live session")
        let catalog = live.modelCatalogID
        let connection = live.session
        _ = try await live.connectedClient?.listModels()
        try await waitUntil("a harness change invalidated the catalog") { live.modelCatalogID != catalog }
        check(live.session == connection, "a sign-in does not reconnect the phone")
        try await waitUntil("unreachable host failed") { old.phase.failure != nil }

        // Background drops every socket; foreground reconnects with a new session.
        let firstSession = live.session
        hosts.setForeground(false)
        check(hosts.hosts.allSatisfy { $0.phase == .disconnected && $0.session == nil }, "background disconnects")
        check(!live.answered, "a host the app let go of is waited for, not offline")
        check(old.answered, "a host that could not be reached stays offline")
        hosts.setForeground(true)
        try await waitUntil("reconnected") { live.phase == .connected && live.session != nil && live.session != firstSession }
        check(live.answered, "the reconnect is its answer")

        // A failing host retries on its own; disconnecting stops it.
        try await waitUntil("unreachable host retried") { old.phase == .connecting || old.phase.failure != nil }
        hosts.disconnect(old.id)
        try await Task.sleep(for: .milliseconds(200))
        check(old.phase == .disconnected, "a stopped host stays stopped")

        // Renaming keeps the connection; forgetting drops the record and the token.
        let session = live.session
        try hosts.edit(liveID, RemoteHostEntry(name: "Renamed", address: "127.0.0.1", port: String(server.port), token: nil))
        check(live.name == "Renamed" && live.session == session && live.phase == .connected, "a rename keeps the connection")
        try hosts.forget(liveID)
        try check(hosts.host(liveID) == nil && tokens.read(liveID) == nil, "forget removes host and token")
        check(MobileHosts(defaults: defaults, tokens: tokens).hosts.map(\.id) == [old.id], "forget is saved")
        await serving.value

        // A host that refuses the token says so, and waits for Edit or Retry instead of retrying
        // on its own (the backoff here is 20 ms, so a retry would show well within the wait).
        let refusing = try Listener()
        let refusals = Locked(0)
        let refusingTask = Task.detached { refusing.refuse(connections: 2, count: refusals) }
        let refusedID = try hosts.add(RemoteHostEntry(name: "Wrong", address: "127.0.0.1", port: String(refusing.port), token: "wrong-token"))
        let refused = hosts.host(refusedID)!
        try await waitUntil("the refused token shown") { refused.phase.failure?.kind == .tokenRefused }
        try await Task.sleep(for: .milliseconds(300))
        check(refusals.value == 1 && refused.phase.failure?.kind == .tokenRefused, "a refused token is not retried on its own")
        hosts.retry(refusedID)
        try await waitUntil("Retry tries once more") { refusals.value == 2 && refused.phase.failure?.kind == .tokenRefused }
        await refusingTask.value

        // A host that no longer accepts the old shared token says to pair again: no retry on its own, and nothing for Retry to fix.
        let retired = try Listener()
        let retiredCount = Locked(0)
        let retiredTask = Task.detached { retired.refuse(connections: 1, count: retiredCount, code: RemoteProtocol.sharedTokenRetiredCode, message: RemoteProtocol.sharedTokenRetiredMessage) }
        let retiredID = try hosts.add(RemoteHostEntry(name: "Mac mini", address: "127.0.0.1", port: String(retired.port), token: "old-shared-token"))
        let retiredHost = hosts.host(retiredID)!
        try await waitUntil("the old shared token's refusal shown") { retiredHost.phase.failure?.kind == .sharedTokenRetired }
        try await Task.sleep(for: .milliseconds(300))
        check(retiredCount.value == 1 && retiredHost.phase.failure?.retries == false, "a retired shared token is not retried on its own")
        check(retiredHost.phase.failure?.message(host: "Mac mini") == "Mac mini no longer accepts the old shared token. Pair again with a code.", "it says to pair again")
        await retiredTask.value

        // A workspace too large to send is the same on every route: the round ends there, so a later dead route doesn't replace the reason.
        let large = try Listener()
        let largeCount = Locked(0)
        let largeTask = Task.detached { large.refuse(connections: 1, count: largeCount, code: RemoteProtocol.stateTooLargeCode, message: "too large") }
        let routed = RemoteHostRecord(name: "Build Mac", routes: [RemoteHostRoute(host: "127.0.0.1", port: large.port),
                                                                 RemoteHostRoute(host: "127.0.0.1", port: 1)])
        let routedDefaults = scratchDefaults("routed")
        routedDefaults.set(RemoteHostRecord.encodeList([routed]), forKey: MobileHosts.recordsKey)
        try tokens.save("test-token", routed.id)
        let routedHosts = MobileHosts(defaults: routedDefaults, tokens: tokens, pause: { _ in try await Task.sleep(for: .seconds(3600)) })
        routedHosts.setForeground(true)
        let largeHost = routedHosts.host(routed.id)!
        try await waitUntil("the two-route host failed") { largeHost.phase.failure != nil }
        check(largeHost.phase.failure?.kind == .workspaceTooLarge && largeHost.phase.failure?.retries == true,
              "too large is kept over a later route, and still retried")
        routedHosts.setForeground(false)
        await largeTask.value
        try await savedState(tokens: tokens, defaults: scratchDefaults("saved"), directory: scratch.appendingPathComponent("state"))
        try await checkAssignmentAccessLifecycle(defaults: scratchDefaults("assignment-access"))
        print("PASS: MobileHosts migration, records without tokens, several hosts over real TCP, pushes, background and foreground, retry and stop, rename, forget, a refused token waits, a retired shared token says to pair again, too large ends the route round, the saved state written at most once per wait, assignment controls disabled until verified")
    }

    /// How often the copy for the next launch is written, with the waits held until the check lets them go.
    @MainActor
    static func savedState(tokens: HostTokens, defaults: UserDefaults, directory: URL) async throws {
        let cache = HostStateCache(directory: directory)
        let soon = Gate(), long = Gate()
        let hosts = MobileHosts(defaults: defaults, tokens: tokens, stateCache: cache, pause: { duration in
            switch duration {
            case MobileHosts.soonSave: try await soon.wait()
            case MobileHosts.pushSave: try await long.wait()
            default: try await Task.sleep(for: .seconds(3600))
            }
        })
        let server = try PushingListener()
        let id = try hosts.add(RemoteHostEntry(name: "Saved", address: "127.0.0.1", port: String(server.port), token: "test-token"))
        let host = hosts.host(id)!
        func state(_ name: String) -> ShepherdState { ShepherdState(spaces: [Space(id: SpaceID(rawValue: "s"), name: name, path: "/tmp")]) }
        func push(_ name: String) async throws {
            server.push(state(name))
            try await waitUntil("\(name) arrives") { host.state.spaces.first?.name == name }
        }
        func saved(_ name: String) async throws {
            try await waitUntil("\(name) saved") { cache.load(id)?.spaces.first?.name == name }
        }
        hosts.setForeground(true)
        try await waitUntil("connected") { host.phase == .connected }

        // Pushes while the connection's save waits are part of it.
        for name in ["a", "b", "c"] { try await push(name) }
        soon.open()
        try await saved("c")
        check(hosts.stateWrites == 1, "one write for a connection and its pushes (\(hosts.stateWrites))")

        // Later ones wait the long time, one write for all of them; an equal state writes nothing.
        for name in ["d", "e", "f"] { try await push(name) }
        try await waitUntil("a long wait") { long.waiting == 1 }
        check(soon.waiting == 0 && hosts.stateWrites == 1, "nothing written before its turn")
        long.open()
        try await saved("f")
        check(hosts.stateWrites == 2, "one write however many pushes (\(hosts.stateWrites))")
        try await push("g")
        try await push("f")
        try await waitUntil("another long wait") { long.waiting == 1 }
        long.open()
        try await Task.sleep(for: .milliseconds(50))
        check(hosts.stateWrites == 2, "an equal state is not written (\(hosts.stateWrites))")

        // Leaving the front writes what was waiting.
        try await push("h")
        hosts.setForeground(false)
        try await saved("h")
        check(hosts.stateWrites == 3, "written on the way out (\(hosts.stateWrites))")

        // A failure during a long wait is saved after the short one.
        hosts.setForeground(true)
        try await waitUntil("back") { host.phase == .connected && soon.waiting == 1 }
        soon.open()
        // Written first, or the push would join the short save.
        try await waitUntil("the reconnect saved") { hosts.stateWrites == 4 }
        try await push("i")
        try await waitUntil("a long wait after the reconnect") { long.waiting >= 1 && soon.waiting == 0 }
        server.drop()
        try await waitUntil("the drop saved on a short wait") { soon.waiting == 1 }
        soon.open()
        try await saved("i")

        // Forgetting a host with a save waiting leaves no file.
        hosts.retry(id)
        try await waitUntil("back again") { host.phase == .connected }
        try await push("j")
        try hosts.forget(id)
        soon.open()
        long.open()
        try await Task.sleep(for: .milliseconds(100))
        check(cache.load(id) == nil, "no file is left or remade")
        server.close()
    }

    @MainActor
    static func checkAssignmentAccessLifecycle(defaults: UserDefaults) async throws {
        let leadID = AgentID()
        let space = Space(name: "acme", path: "/tmp/acme")
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Held", brief: "go", spaceID: space.id), at: Date())
        _ = lead.claimRemote(work, remote: OrchestratorRemote(dispatchID: UUID(), hostID: UUID(),
                             name: "Mac mini", repoKey: "acme/web", commit: "abc"),
                             model: "stub/model-a", thinking: .off, at: Date())
        var agent = Agent(id: leadID, name: "Lead", spaceID: space.id, tabID: TabID(), status: .working)
        agent.orchestrator = lead
        let state = ShepherdState(spaces: [space], agents: [agent])

        let gate = AssignmentAccessListener(state: state)
        defer { gate.close() }
        let tokens = HostTokens.memory()
        let hosts = MobileHosts(defaults: defaults, tokens: tokens, pause: { _ in try await Task.sleep(for: .milliseconds(20)) })
        let id = try hosts.add(RemoteHostEntry(name: "Lead Mac", address: "127.0.0.1", port: String(gate.port), token: "test-token"))
        let host = hosts.host(id)!
        check(!host.canControlAssignments(lead: leadID), "disabled before connect")

        // Denied by default even when host advertises assignmentControlCapability.
        hosts.setForeground(true)
        try await waitUntil("connected with assignmentControl capability") {
            host.phase == RemoteHostPhase.connected && host.supports(RemoteProtocol.assignmentControlCapability)
        }
        try await waitUntil("initial verification queried") { gate.accessQueries >= 1 }
        check(!host.canControlAssignments(lead: leadID), "remains disabled when host refuses assignmentAccess")

        // Explicit grant verified on live session enables control.
        gate.allowAccess = true
        let granted = await host.refreshAssignmentAccess(lead: leadID)
        check(granted, "verified grant returns true")
        check(host.canControlAssignments(lead: leadID), "enabled only after verification")

        // Local refusal immediately disables controls.
        host.clearAssignmentAccess(lead: leadID)
        check(!host.canControlAssignments(lead: leadID), "disabled immediately on refusal")

        // Server nativeThreadChanged push refreshes access automatically (grant & revoke).
        gate.allowAccess = true
        gate.pushNativeThreadChanged(leadID)
        try await waitUntil("nativeThreadChanged enabled verified access") { host.canControlAssignments(lead: leadID) }
        gate.allowAccess = false
        gate.pushNativeThreadChanged(leadID)
        try await waitUntil("nativeThreadChanged revoked verified access") { !host.canControlAssignments(lead: leadID) }
        gate.allowAccess = true

        // Capability drop clears verified access and keeps it disabled.
        let beforeDrop = await host.refreshAssignmentAccess(lead: leadID)
        check(beforeDrop, "re-verified before capability drop")
        check(host.canControlAssignments(lead: leadID), "enabled before capability drop")
        gate.pushCapabilities([RemoteProtocol.nativeThreadCapability])
        try await waitUntil("capability dropped") { !host.supports(RemoteProtocol.assignmentControlCapability) }
        check(!host.canControlAssignments(lead: leadID), "disabled when assignmentControl capability drops")

        // Disconnect and reconnect starts disabled again until re-verified.
        gate.allowAccess = false
        gate.pushCapabilities([RemoteProtocol.nativeThreadCapability, RemoteProtocol.orchestratorsCapability, RemoteProtocol.assignmentControlCapability])
        try await waitUntil("capability restored") { host.supports(RemoteProtocol.assignmentControlCapability) }
        gate.allowAccess = true
        let restored = await host.refreshAssignmentAccess(lead: leadID)
        check(restored, "re-verified after capability restored")
        check(host.canControlAssignments(lead: leadID), "enabled before disconnect")
        gate.allowAccess = false
        hosts.setForeground(false)
        check(!host.canControlAssignments(lead: leadID), "disabled on disconnect")
        let beforeQueries = gate.accessQueries
        hosts.setForeground(true)
        try await waitUntil("reconnected and re-verified") { host.phase == RemoteHostPhase.connected && gate.accessQueries > beforeQueries }
        check(!host.canControlAssignments(lead: leadID), "disabled after reconnect when host revokes grant")
        hosts.setForeground(false)
    }

    static func check(_ condition: @autoclosure () throws -> Bool, _ what: String) rethrows {
        guard try condition() else { fatalError("FAILED: \(what)") }
    }

    @MainActor
    static func waitUntil(_ what: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        fatalError("timed out: \(what)")
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Holds each wait until the check opens it; a cancelled wait throws.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [UUID: CheckedContinuation<Void, Error>] = [:]

    var waiting: Int { lock.withLock { held.count } }

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { held[id] = continuation }
                // Cancelled before it was held: the handler found nothing to resume.
                if Task.isCancelled { lock.withLock { held.removeValue(forKey: id) }?.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { held.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }

    func open() {
        let all = lock.withLock { let all = held; held = [:]; return all }
        for continuation in all.values { continuation.resume() }
    }
}

/// A host that serves one connection after another, pushing what the check says.
final class PushingListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var client: Int32 = -1

    init() throws {
        let (fd, port) = loopbackListen(backlog: 4)
        self.fd = fd
        self.port = port
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            let next = accept(fd, nil, nil)
            guard next >= 0 else { return }
            var one: Int32 = 1
            _ = setsockopt(next, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            do {
                guard case .hello(let id, _, _, _, _) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(next)) else { continue }
                try loopbackWrite(next, .helloOk(id: id, protocolVersion: RemoteProtocol.version,
                                                 capabilities: [RemoteProtocol.nativeThreadCapability]), lock: lock)
                guard case .stateFetch(let fetch) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(next)) else { continue }
                // Before the reply: the check may push as soon as the phone is connected.
                lock.withLock { client = next }
                try loopbackWrite(next, .state(id: fetch, state: ShepherdState()), lock: lock)
                while true { _ = try loopbackReadLine(next) }
            } catch {}
            lock.withLock { if client == next { client = -1 } }
            Darwin.close(next)
        }
    }

    func push(_ state: ShepherdState) {
        let fd = lock.withLock { client }
        precondition(fd >= 0, "no connection to push to")
        try? loopbackWrite(fd, .stateChanged(state: state), lock: lock)
    }

    /// Ends the connection from the host's side.
    func drop() {
        let fd = lock.withLock { client }
        if fd >= 0 { _ = shutdown(fd, SHUT_RDWR) }
    }

    func close() {
        drop()
        _ = Darwin.close(fd)
    }
}

/// A host that answers hello and the state fetch, pushes one state, and holds the socket until
/// the client closes it.
final class Listener: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    init() throws {
        let (fd, port) = loopbackListen(backlog: 4)
        self.fd = fd
        self.port = port
    }

    deinit { close(fd) }

    func serve(connections: Int, pushed: ShepherdState) {
        for index in 0..<connections {
            let client = accept(fd, nil, nil)
            precondition(client >= 0)
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            do {
                guard case .hello(let id, let token, _, _, let capabilities) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(client)),
                      token == "test-token", capabilities?.contains(RemoteProtocol.harnessAccountsCapability) == true
                else { fatalError("expected hello with the token and harness changes") }
                try write(client, .helloOk(id: id, protocolVersion: RemoteProtocol.version,
                                           capabilities: [RemoteProtocol.nativeThreadCapability, RemoteProtocol.harnessAccountsCapability]))
                guard case .stateFetch(let fetch) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(client)) else {
                    fatalError("expected a state fetch")
                }
                try write(client, .state(id: fetch, state: ShepherdState()))
                try write(client, .stateChanged(state: pushed))
                if index == 0 {
                    guard case .listModels(let request, _) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(client)) else {
                        fatalError("expected the initial catalog request")
                    }
                    try write(client, .models(id: request, models: [], defaultModel: nil))
                    try write(client, .settingsChanged(page: .harnessAccounts))
                }
                _ = try? loopbackReadLine(client)
            } catch {
                fatalError("host failed: \(error)")
            }
            close(client)
        }
    }

    /// Refuses each hello the way a host refuses a wrong token (a final reply, then close),
    /// counting the connections.
    func refuse(connections: Int, count: Locked<Int>, code: String = RemoteProtocol.unauthorizedCode, message: String = "bad token") {
        for _ in 0..<connections {
            let client = accept(fd, nil, nil)
            precondition(client >= 0)
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            count.value += 1
            do {
                guard case .hello(let id, _, _, _, _) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(client)) else {
                    fatalError("expected hello")
                }
                try write(client, .error(id: id, code: code, message: message))
            } catch {
                fatalError("refusing host failed: \(error)")
            }
            close(client)
        }
    }

    private func write(_ fd: Int32, _ reply: RemoteReply) throws {
        let data = try NDJSON.encode(reply)
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, data.count) }
        guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
    }
}

final class AssignmentAccessListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let state: ShepherdState
    private let lock = NSLock()
    private var client: Int32 = -1
    private var storedAllow = false
    private var storedQueries = 0

    var allowAccess: Bool {
        get { lock.withLock { storedAllow } }
        set { lock.withLock { storedAllow = newValue } }
    }
    var accessQueries: Int { lock.withLock { storedQueries } }

    init(state: ShepherdState) {
        self.state = state
        let (fd, port) = loopbackListen(backlog: 4)
        self.fd = fd
        self.port = port
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            let next = accept(fd, nil, nil)
            guard next >= 0 else { return }
            var one: Int32 = 1
            _ = setsockopt(next, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            do {
                guard case .hello(let id, _, _, _, _) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(next)) else { continue }
                try loopbackWrite(next, .helloOk(id: id, protocolVersion: RemoteProtocol.version,
                                                 capabilities: [RemoteProtocol.nativeThreadCapability,
                                                                RemoteProtocol.orchestratorsCapability,
                                                                RemoteProtocol.assignmentControlCapability]), lock: lock)
                guard case .stateFetch(let fetch) = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(next)) else { continue }
                lock.withLock { client = next }
                try loopbackWrite(next, .state(id: fetch, state: state), lock: lock)
                while true {
                    let req = try NDJSON.decode(RemoteRequest.self, from: loopbackReadLine(next))
                    if case .assignmentAccess(let reqID, _) = req {
                        let ok = lock.withLock { storedQueries += 1; return storedAllow }
                        let reply: RemoteReply = ok ? .ok(id: reqID) : .error(id: reqID, code: "forbidden", message: "Read only.")
                        try loopbackWrite(next, reply, lock: lock)
                    }
                }
            } catch {}
            lock.withLock { if client == next { client = -1 } }
            Darwin.close(next)
        }
    }

    func pushCapabilities(_ capabilities: [String]) {
        let fd = lock.withLock { client }
        precondition(fd >= 0, "no connection")
        try? loopbackWrite(fd, .capabilitiesChanged(capabilities: capabilities), lock: lock)
    }

    func pushNativeThreadChanged(_ agentID: AgentID) {
        let fd = lock.withLock { client }
        precondition(fd >= 0, "no connection")
        try? loopbackWrite(fd, .nativeThreadChanged(agentID: agentID), lock: lock)
    }

    func close() {
        let fd = lock.withLock { client }
        if fd >= 0 { _ = shutdown(fd, SHUT_RDWR) }
        _ = Darwin.close(self.fd)
    }
}
