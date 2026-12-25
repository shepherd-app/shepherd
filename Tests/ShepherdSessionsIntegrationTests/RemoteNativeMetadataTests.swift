import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Remote native metadata", .integrationTimeLimit)
struct RemoteNativeMetadataTests {
    @Test func oversizedQuestionsRefuseTheDigestWithoutTruncatingSnapshotAnswers() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let options = [String(repeating: "a", count: 36 * 1024), "No"]
        let script: [String: Any] = ["prompts": ["digest oversized fixture": [["ask": ["title": "Choose", "options": options]]]]]
        try JSONSerialization.data(withJSONObject: script).write(to: r.host.dir.appendingPathComponent("project-script.json"))
        let pi = try await PiAgent.launch(on: r.host)
        let ready = try await pi.snapshot { !$0.piSessionID.isEmpty && $0.supportedActions.contains("send") }
        _ = try await pi.send("digest oversized fixture", from: ready)
        let snapshot = try await pi.snapshot { !$0.dialogs.isEmpty }
        let client = try await r.typed()
        defer { client.disconnect() }
        do {
            _ = try await client.fleetDigest(agentID: pi.agent.id)
            Issue.record("oversized digest accepted")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "too_large") }
        guard case .snapshot(let fallback) = try await client.nativeThread(agentID: pi.agent.id, request: .snapshot()) else {
            Issue.record("expected snapshot fallback"); return
        }
        #expect(fallback.dialogs.first?.options == options)
        #expect(fallback.dialogs == snapshot.dialogs)
    }

    @Test func liveRevisionsIncludeStatusDialogsGoalsQueueAndSubagentMetadata() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        var before = try await t.ready()
        let records = [
            #"{"type":"agent_start"}"#,
            #"{"type":"extension_ui_request","id":"q","method":"select","title":"Choose","options":["Yes","No"]}"#,
            try GoalProjectionTests.widget(NativeGoal(id: GoalProjectionTests.id, text: "Tests pass", state: .checking))
        ]
        for record in records {
            let after = try await t.feedThenSnapshot(record)
            #expect(after.revision > before.revision)
            #expect(FleetDigest(after) != FleetDigest(before))
            guard case .snapshot = await t.request(.snapshot(afterRevision: before.revision)) else {
                Issue.record("metadata change incorrectly returned unchanged"); return
            }
            before = after
        }
        _ = await t.request(.queue(expectedSessionID: before.piSessionID, generation: before.generation,
            operationID: UUID(), action: .setMode(mode: .all)))
        let queued = try await t.snapshot()
        #expect(queued.revision > before.revision)
        await withCheckedContinuation { continuation in
            t.queue.async {
                t.state.setSubagents([ChildRun(runID: "child", label: "Child", state: "running", needsAttention: true)])
                continuation.resume()
            }
        }
        let child = try await t.snapshot()
        #expect(child.revision > queued.revision)
        #expect(FleetDigest(child).subagentsLive == 1)
        #expect(await t.request(.snapshot(afterRevision: child.revision))
            == .unchanged(piSessionID: child.piSessionID, generation: child.generation, revision: child.revision))
    }

    @Test func theDefaultDigestRateBudgetRefusesExcessReads() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host)
        let snapshot = try await pi.ready()
        let raw = try RawRemote(port: r.port)
        try await raw.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities)
        let session = NativeThreadSession(piSessionID: snapshot.piSessionID, generation: snapshot.generation)
        var burst = Data()
        for id in 2...66 {
            burst.append(try NDJSON.encode(RemoteRequest.fleetDigest(id: id, agentID: pi.agent.id, session: session, revision: snapshot.revision)))
        }
        try raw.sendRaw(burst)
        var refused = 0
        for _ in 2...66 {
            if case .error(_, "busy", _) = try await raw.next() { refused += 1 }
        }
        #expect(refused >= 1, "65 reads in one burst must hit the default 64/second limit")
    }

    /// This Mac's app hears of new output soon enough to draw it smoothly; a paired device's hints
    /// gather changes far longer. One hint follows each change and none arrives beside them.
    @Test func thisMacsAppIsHintedSoonerThanAPairedDevice() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host)
        _ = try await pi.snapshot("the bootstrap to land") { !$0.messages.isEmpty && $0.stats != nil && $0.commands != nil }
        let path = r.host.dir.appendingPathComponent("h.sock").path
        let tokenURL = r.host.dir.appendingPathComponent("local-token")
        try r.server.startLocalListener(path: path, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let local = RemoteHostClient(localSocket: path)
        _ = try await local.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        let paired = try await r.typed()
        defer { local.disconnect(); paired.disconnect() }
        let localHints = Locked(0)
        let pairedHints = Locked(0)
        local.onNativeThreadChanged = { _ in localHints.withValue { $0 += 1 } }
        paired.onNativeThreadChanged = { _ in pairedHints.withValue { $0 += 1 } }
        try await local.subscribeNativeThreads([pi.agent.id])
        try await paired.subscribeNativeThreads([pi.agent.id])
        let children = try ExtensionClient(path: r.host.socketPath)
        defer { children.closeConnection() }
        try children.send(.helloChildren(agentID: pi.agent.id))

        let changes = 8
        for change in 1...changes {
            let child = ChildRun(runID: "child", label: "step \(change)", state: "running")
            try children.send(.setAgentChildren(agentID: pi.agent.id, children: [child]))
            try await eventually("this Mac's hint for change \(change)") { localHints.current >= change }
        }
        try await eventually("the paired device's hint") { pairedHints.current > 0 }
        #expect(localHints.current == changes)
        #expect(pairedHints.current < changes, "\(pairedHints.current) paired hints for \(changes) changes")
    }

    @Test func subscriptionsAreScopedAndReplaceable() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host)
        let ready = try await pi.ready()
        let client = try await r.typed()
        guard case .digest(let digest) = try await client.fleetDigest(agentID: pi.agent.id) else { Issue.record("expected live digest"); return }
        #expect(try await client.fleetDigest(agentID: pi.agent.id, session: digest.session, revision: digest.revision)
            == .unchanged(piSessionID: digest.session.piSessionID, generation: digest.session.generation, revision: digest.revision))
        let witness = try await r.typed()
        defer { client.disconnect(); witness.disconnect() }
        let hints = Locked<[AgentID]>([])
        let witnessHints = Locked<[AgentID]>([])
        client.onNativeThreadChanged = { id in hints.withValue { $0.append(id) } }
        witness.onNativeThreadChanged = { id in witnessHints.withValue { $0.append(id) } }
        try await client.subscribeNativeThreads([pi.agent.id])
        try await witness.subscribeNativeThreads([pi.agent.id])
        _ = try await pi.send("hello", from: ready)
        try await eventually("both subscribed clients receive revision invalidation") { !hints.current.isEmpty && !witnessHints.current.isEmpty }
        #expect(hints.current.allSatisfy { $0 == pi.agent.id })
        try await client.subscribeNativeThreads([])
        let count = hints.current.count
        witnessHints.withValue { $0.removeAll() }
        let settled = try await pi.snapshot { !$0.running }
        _ = try await pi.send("hello again", from: settled)
        try await eventually("a subsequent watched revision") { !witnessHints.current.isEmpty }
        #expect(hints.current.count == count, "unsubscribing suppresses pending hints")
        try await client.subscribeNativeThreads([pi.agent.id])
        client.disconnect()
        _ = try await client.connect(host: "127.0.0.1", port: r.port, token: r.token, clientName: "reconnected")
        witnessHints.withValue { $0.removeAll() }
        let reconnected = try await pi.snapshot { !$0.running }
        _ = try await pi.send("after reconnect", from: reconnected)
        try await eventually("the witness sees the reconnect-era revision") { !witnessHints.current.isEmpty }
        #expect(hints.current.count == count, "a new connection starts unsubscribed")
        try await client.subscribeNativeThreads([pi.agent.id])
        let resumed = try await pi.snapshot { !$0.running }
        _ = try await pi.send("after resubscribe", from: resumed)
        try await eventually("explicit resubscription restores hints") { hints.current.count > count }
        let raw = try RawRemote(port: r.port)
        try await raw.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities)
        try raw.send(.nativeThreadSubscribe(id: 2, agentIDs: Array(repeating: pi.agent.id, count: 65)))
        guard case .error(2, "unsupported", _) = try await raw.next() else { Issue.record("host accepted excessive watch set"); return }
        do {
            try await client.subscribeNativeThreads(Array(repeating: pi.agent.id, count: 65))
            Issue.record("oversized subscription accepted")
        } catch { }
        do {
            try await client.subscribeNativeThreads([AgentID()])
            Issue.record("foreign subscription accepted")
        } catch { }
    }

    /// Two devices poll one streaming thread, one that reads deltas and one that doesn't: both hold the host's page.
    @Test func aPolledThreadIsSentWhatChangedAndStaysTheHostsPage() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host, env: ["STUB_PI_STRESS": "40,2,60,10"])
        _ = try await pi.ready()
        let id = pi.agent.id
        let current = try RawRemote(port: r.port)
        try await current.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities)
        let older = try RawRemote(port: r.port)
        try await older.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.nativeThreadDeltaCapability })
        func next(_ raw: RawRemote, _ requestID: Int) async throws -> RemoteReply {
            try await raw.frames { reply in
                switch reply {
                case .nativeThread(requestID, _), .nativeThreadDelta(requestID, _), .error(requestID, _, _), .ok(requestID): true
                default: false
                }
            }.last!
        }
        try current.send(.nativeThread(id: 2, agentID: id, request: .snapshot()))
        guard case .nativeThread(2, .snapshot(var held)) = try await next(current, 2) else { Issue.record("expected a page"); return }
        var heldID: Int?
        var pages: [UInt64: NativeThreadSnapshot] = [:]
        var deltas = 0, whole = 0, compared = 0, requestID = 10
        var deltaBytes = 0, pageBytes = 0
        func pull(_ raw: RawRemote, held name: Int?) async throws -> RemoteReply {
            requestID += 1
            try raw.send(.nativeThreadPull(id: requestID, agentID: id, pull: NativeThreadPull(piSessionID: held.piSessionID, revision: held.revision, held: name)))
            return try await next(raw, requestID)
        }
        func poll() async throws {
            let reply = try await pull(current, held: heldID)
            switch reply {
            case .nativeThreadDelta(let answered, let delta):
                held = try #require(delta.applied(to: held))
                deltas += 1
                deltaBytes += try NDJSON.encode(reply).count
                pageBytes += try NDJSON.encode(RemoteReply.nativeThread(id: answered, result: .snapshot(value: held))).count
                heldID = answered
            case .nativeThread(let answered, .snapshot(let page)):
                held = page
                whole += 1
                heldID = answered
            case .nativeThread(_, .unchanged): break
            default: Issue.record("answered \(reply)")
            }
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, deltas < 40 {
            try await poll()
            pages[held.revision] = held
            requestID += 1
            try older.send(.nativeThread(id: requestID, agentID: id, request: .snapshot(expectedSessionID: held.piSessionID, afterRevision: 0)))
            guard case .nativeThread(_, .snapshot(let page)) = try await next(older, requestID) else { Issue.record("expected a page"); return }
            if let same = pages[page.revision] {
                compared += 1
                #expect(same == page)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(deltas == 40 && compared > 0)
        #expect(whole <= 2, "\(whole) whole pages")
        #expect(deltaBytes * 5 < pageBytes, "\(deltaBytes) B for \(pageBytes) B of pages")

        // A page this host didn't send last, one a new connection never sent, and one let go: each is answered whole.
        _ = try await pi.snapshot("the replies to end") { !$0.running }
        try await pi.historySettled()
        try await poll()
        #expect(held == (try await pi.snapshot()))
        held.revision -= 1
        guard case .nativeThread(_, .snapshot(let stale)) = try await pull(current, held: heldID.map { $0 - 1 }) else { Issue.record("expected a page"); return }
        #expect(stale == (try await pi.snapshot()))
        let kept = requestID
        let reconnected = try RawRemote(port: r.port)
        try await reconnected.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities)
        guard case .nativeThread(_, .snapshot) = try await pull(reconnected, held: kept) else { Issue.record("expected a page"); return }
        requestID += 1
        try reconnected.send(.nativeThreadSubscribe(id: requestID, agentIDs: []))
        let named = requestID - 1
        _ = try await next(reconnected, requestID)
        guard case .nativeThread(_, .snapshot) = try await pull(reconnected, held: named) else { Issue.record("expected a page"); return }

        // Only a client that listed it is served a pull.
        guard case .error(_, "unsupported", _) = try await pull(older, held: nil) else { Issue.record("expected a refusal"); return }
    }

    /// The typed client end to end, across a dropped connection: every answer is whole, and the page a client that reads no deltas gets.
    @Test func theTypedClientReturnsWholePagesAcrossAReconnect() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host, env: ["STUB_PI_STRESS": "40,2,60,10"])
        _ = try await pi.ready()
        let client = try await r.typed()
        defer { client.disconnect() }
        let older = try RawRemote(port: r.port)
        try await older.hello(token: r.token, capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.nativeThreadDeltaCapability })
        var requestID = 10, compared = 0
        func plain() async throws -> NativeThreadSnapshot? {
            requestID += 1
            let id = requestID
            try older.send(.nativeThread(id: id, agentID: pi.agent.id, request: .snapshot()))
            guard case .nativeThread(_, .snapshot(let page))? = try await older.frames(until: { if case .nativeThread(id, _) = $0 { true } else { false } }).last else { return nil }
            return page
        }
        for connection in 0..<2 {
            if connection > 0 {
                client.disconnect()
                _ = try await client.connect(host: "127.0.0.1", port: r.port, token: r.token, clientName: "again")
            }
            guard var held = try await client.nativeThread(agentID: pi.agent.id, request: .snapshot()).snapshotValue else { Issue.record("no page"); return }
            // The stub is silent for its first 2 s; both connections must see the reply grow.
            let enough = client.threadDeltasApplied + 5, deadline = ContinuousClock.now + .seconds(15)
            while client.threadDeltasApplied < enough, ContinuousClock.now < deadline {
                switch try await client.nativeThread(agentID: pi.agent.id, request: .snapshot(expectedSessionID: held.piSessionID, afterRevision: held.revision)) {
                case .snapshot(let page):
                    #expect(page.revision > held.revision && page.messages.count >= 40)
                    held = page
                    if let whole = try await plain(), whole.revision == page.revision {
                        compared += 1
                        // Every page loses the actions this host backs with no capability, however it came.
                        #expect(.snapshot(value: page) == RemoteHostClient.incoming(.snapshot(value: whole), capabilities: client.capabilities))
                    }
                case .unchanged: break
                case let other: Issue.record("answered \(other)")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(client.threadDeltasApplied >= 10 && compared > 0, "\(client.threadDeltasApplied) deltas, \(compared) compared")
        let settled = try await pi.snapshot("the replies to end") { !$0.running }
        try await pi.historySettled()
        let last = try await pi.snapshot()
        var read = settled
        // On from the page held, as a poll goes: the last one is a delta too, or nothing changed.
        if let page = try await client.nativeThread(agentID: pi.agent.id, request: .snapshot()).snapshotValue { read = page }
        if let page = try await client.nativeThread(agentID: pi.agent.id, request: .snapshot(expectedSessionID: read.piSessionID, afterRevision: read.revision)).snapshotValue { read = page }
        #expect(read.messages == last.messages && read.provisional == last.provisional)
    }
}
