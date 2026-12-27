import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// What a client that lists `state.delta.v1` is pushed, and that it reads the same workspace as one that doesn't.
/// `RawRemote.next` puts each delta into the workspace it holds and fails when one does not follow it.
@Suite("Remote state deltas", .integrationTimeLimit)
struct RemoteStateDeltaTests {
    private struct Rig {
        let remote: RemoteHost
        let agents: [AgentID]

        init(agents count: Int, nameBytes: Int = 12) async throws {
            remote = try RemoteHost()
            let space = Fixture.space()
            let fixtures = (0..<count).map { Fixture.agent(in: space, name: String(repeating: "n", count: nameBytes) + "\($0)") }
            try await remote.host.seed(Fixture.workspace(fixtures, space: space))
            agents = fixtures.map(\.agent.id)
        }

        /// A client that has fetched the workspace, as every client does first.
        func client(deltas: Bool = true, receiveBufferBytes: Int32? = nil) async throws -> RawRemote {
            let raw = try RawRemote(port: remote.port, receiveBufferBytes: receiveBufferBytes)
            try await raw.hello(token: remote.token, capabilities: RemoteProtocol.clientCapabilities.filter {
                deltas || $0 != RemoteProtocol.stateDeltaCapability
            })
            _ = try await fetched(raw, id: 50)
            return raw
        }

        func fetched(_ raw: RawRemote, id: Int) async throws -> ShepherdState {
            try raw.send(.stateFetch(id: id))
            let frames = try await raw.frames(until: { if case .state(id, _) = $0 { true } else { false } })
            guard case .state(_, let state)? = frames.last else { throw WireError("no state") }
            return state
        }

        func change(_ body: @escaping @Sendable (inout ShepherdState) -> Void) async throws {
            let server = remote.server
            try await server.enqueue { try server.mutateState(body) }
        }

        func work(_ index: Int) async throws {
            let id = agents[index]
            try await change { state in
                if let at = state.agents.firstIndex(where: { $0.id == id }) { state.agents[at].status = .working }
            }
        }
    }

    /// Without thumbnails, which a push names by revision and a fetch carries.
    private func plain(_ state: ShepherdState) -> ShepherdState {
        var state = state
        state.sidebarIcons = nil
        state.sidebarIconRevision = nil
        return state
    }

    private func working(_ reply: RemoteReply) -> Int? {
        if case .stateChanged(let state) = reply { return state.agents.filter { $0.status == .working }.count }
        return nil
    }

    @Test func oneStatusChangeIsPushedAloneAndEncodesNoWorkspace() async throws {
        let rig = try await Rig(agents: 100)
        defer { rig.remote.stop() }
        let client = try await rig.client(), before = rig.remote.server.encodedStateFrames
        for index in 0..<3 {
            try await rig.work(index)
            let pushed = try await client.frames(until: { working($0) == index + 1 })
            #expect(client.lastLine.count < 1_500, "\(client.lastLine.count) B for one status")
            guard case .stateChanged(let state)? = pushed.last else { return }
            #expect(try await plain(state) == plain(rig.fetched(client, id: 100 + index)))
        }
        #expect(rig.remote.server.encodedStateFrames == before)
    }

    /// Either side without the capability: the frames of before it, byte for byte.
    @Test(arguments: [true, false]) func anOlderClientOrHostSendsAndReadsTheWholeWorkspace(olderHost: Bool) async throws {
        let rig = try await Rig(agents: 20)
        defer { rig.remote.stop() }
        if olderHost { rig.remote.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.stateDeltaCapability } }
        let client = try await rig.client(deltas: olderHost)
        try await rig.work(0)
        guard case .stateChanged(let state)? = try await client.frames(until: { working($0) == 1 }).last else { return }
        #expect(String(decoding: client.lastLine, as: UTF8.self).contains(#""type":"stateChanged""#))
        #expect(client.lastLine + Data([0x0A]) == (try NDJSON.encode(RemoteReply.stateChanged(state: state))))
        #expect(state.agents.count == 20)
    }

    /// The host hides a design, the agent that draws it and a thread that moved away from this client. What changes in
    /// them, and a thread that is hidden from now on, reaches it in no delta.
    @Test func aDeltaCarriesNothingTheClientsWholeWorkspaceLeavesOut() async throws {
        let rig = try await Rig(agents: 6)
        defer { rig.remote.stop() }
        let home = Space.designs(), designID = DesignID(), drawer = Fixture.agent(in: home, name: "secret drawer")
        let gone = Fixture.agent(in: rig.remote.server.state.spaces[0], name: "secret moved")
        let moved = MovedTo(hostID: UUID(), hostName: "secret Mac", at: 1, moveID: UUID())
        try await rig.change { state in
            state.spaces.append(home)
            state.tabs += [drawer.tab, gone.tab]
            state.agents += [drawer.agent, gone.agent]
            state.agents[6].designID = designID
            state.agents[7].movedTo = moved
            state.designs = [Design(id: designID, name: "secret design", agentID: drawer.agent.id, createdAt: 1)]
        }
        let client = try await rig.client()
        func pushed(_ count: Int) async throws -> ShepherdState? {
            guard case .stateChanged(let state)? = try await client.frames(until: { working($0) == count }).last else { return nil }
            #expect(String(decoding: client.lastLine, as: UTF8.self).contains(#""type":"stateDelta""#))
            for hidden in ["secret", designID.rawValue, drawer.agent.id.rawValue, drawer.tab.id.rawValue, gone.agent.id.rawValue] {
                #expect(!String(decoding: client.lastLine, as: UTF8.self).contains(hidden), "\(hidden) was sent")
            }
            return state
        }

        try await rig.change { state in
            state.agents[6].name = "secret drawing"; state.agents[6].status = .working
            state.agents[7].name = "secret elsewhere"
            state.designs[0].name = "secret board"
            state.agents[0].status = .working
        }
        let first = try #require(try await pushed(1))
        #expect(try await plain(first) == plain(rig.fetched(client, id: 60)))

        let hiddenNow = rig.agents[1]
        try await rig.change { state in
            state.agents[1].movedTo = moved
            state.agents[1].name = "secret now"
            state.agents[2].status = .working
        }
        let second = try #require(try await pushed(2))
        #expect(!second.agents.contains { $0.id == hiddenNow } && second.agents.count == 5)
        #expect(try await plain(second) == plain(rig.fetched(client, id: 61)))
    }

    /// Pushes a slow client had not begun to read are replaced by newer ones. Each delta it is sent still starts
    /// from the one before it, replies between them included.
    @Test func aSlowClientsDroppedPushesLeaveNoGap() async throws {
        let rig = try await Rig(agents: 300)
        defer { rig.remote.stop() }
        let client = try await rig.client(receiveBufferBytes: 4096)
        // Replies nobody reads fill the socket, so what follows waits on the host.
        for id in 200..<207 { try client.send(.stateFetch(id: id)) }
        for index in 0..<40 {
            try await rig.work(index)
            if index % 9 == 4 { try client.send(.fleetIdentify(id: 300 + index)) }
        }
        let frames = try await client.frames(until: { working($0) == 40 }, timeout: .seconds(30))
        guard case .stateChanged(let state)? = frames.last else { return }
        #expect(frames.compactMap(working).count < 40, "nothing was dropped, so this proved nothing")
        #expect(try await plain(state) == plain(rig.fetched(client, id: 400)))
    }

    /// Each new connection starts from its own fetch, whatever the ones before it held when they dropped.
    @Test func aStormOfReconnectsEncodesNoWorkspaceButItsFetches() async throws {
        let rig = try await Rig(agents: 60)
        defer { rig.remote.stop() }
        let before = rig.remote.server.encodedStateFrames
        for round in 0..<20 {
            let client = try await rig.client()
            try await rig.work(round)
            // Every other one drops with its push unread.
            guard round % 2 == 0 else { client.closeConnection(); continue }
            guard case .stateChanged(let state)? = try await client.frames(until: { working($0) == round + 1 }).last else { return }
            #expect(state.agents.map(\.status) == rig.remote.server.state.agents.map(\.status))
            client.closeConnection()
        }
        #expect(rig.remote.server.encodedStateFrames == before)
    }

    /// A workspace that outgrows the frame cap while a client is connected still reaches it. A client that connects
    /// after that is refused as before.
    @Test func aWorkspaceThatOutgrowsTheFrameCapStillReachesAConnectedClient() async throws {
        let rig = try await Rig(agents: 10, nameBytes: 95_000)
        defer { rig.remote.stop() }
        let client = try await rig.client(), space = rig.remote.server.state.spaces[0]
        for index in 0..<4 {
            let added = Fixture.agent(in: space, name: String(repeating: "m", count: 95_000), status: .working)
            try await rig.change { $0.tabs.append(added.tab); $0.agents.append(added.agent) }
            guard case .stateChanged(let state)? = try await client.frames(until: { working($0) == index + 1 }).last else { return }
            #expect(state.agents.map(\.id) == rig.remote.server.state.agents.map(\.id))
        }
        #expect(try NDJSON.encode(RemoteReply.stateChanged(state: rig.remote.server.state)).count > NDJSON.maxPayloadBytes)
        await #expect(throws: RemoteHostClientError.self) { _ = try await rig.remote.typed() }
    }

    /// The typed client, connected to a host the test plays.
    private struct Played {
        let host: RawRemote, client: RemoteHostClient, shown = Locked<[String]>([])

        static func state(_ name: String) -> ShepherdState { ShepherdState(spaces: [Space(id: SpaceID(rawValue: "s"), name: name, path: "/tmp/s")]) }

        /// Connected, and handed the workspace "one".
        init() async throws {
            var pair: [Int32] = [0, 0]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let clientEnd = pair[0]
            _ = fcntl(clientEnd, F_SETFL, fcntl(clientEnd, F_GETFL) | O_NONBLOCK)
            host = RawRemote(connected: pair[1])
            client = RemoteHostClient(socketOpen: { _, _ in clientEnd })
            let shown = shown, client = client
            client.onStateChanged = { state in shown.withValue { $0.append(state.spaces[0].name) } }
            async let connected = client.connect(host: "acme.invalid", port: 7433, token: "t", clientName: "c")
            guard case .hello(let hello, _, _, _, let listed) = try await host.nextRequest() else { throw WireError("expected hello") }
            #expect(listed?.contains(RemoteProtocol.stateDeltaCapability) == true)
            try push(.helloOk(id: hello, protocolVersion: RemoteProtocol.version, capabilities: [RemoteProtocol.stateDeltaCapability]))
            try push(.state(id: try await fetch(), state: Self.state("one")))
            #expect(try await connected.spaces[0].name == "one")
        }

        func push(_ reply: RemoteReply) throws { try host.sendRaw(NDJSON.encode(reply)) }
        func delta(_ base: Int, _ old: String, _ new: String) throws {
            try push(.stateDelta(base: base, sequence: base + 1, delta: ShepherdStateDelta(from: Self.state(old), to: Self.state(new))))
        }
        /// The id of the next request, which must be for the workspace.
        func fetch() async throws -> Int {
            let request = try await host.nextRequest()
            guard case .stateFetch(let id) = request else { throw WireError("expected a fetch, not \(request)") }
            return id
        }
        func shows(_ name: String) async throws { try await eventually("\(name) to be shown") { shown.current.last == name } }
        func close() { client.disconnect(); host.closeConnection() }
    }

    /// The typed client hands on what it rebuilt; a delta that does not follow what it holds makes it ask for the
    /// workspace, and the deltas before the answer are not used.
    @Test func aGapMakesTheClientAskForTheWorkspace() async throws {
        let played = try await Played()
        defer { played.close() }
        try played.delta(0, "one", "two")
        try await played.shows("two")
        // One went missing: 1 to 2 never came.
        try played.delta(2, "three", "four")
        let again = try await played.fetch()
        try played.delta(3, "four", "five")
        try played.push(.state(id: again, state: Played.state("five")))
        try played.delta(0, "five", "six")
        try await played.shows("six")
        #expect(!played.shown.current.contains("four"))
    }

    /// The host says no more after the gap, so only asking again can correct what is shown.
    @Test func aRefusedWorkspaceIsAskedForAgainWithNoPushToPromptIt() async throws {
        let played = try await Played()
        defer { played.close() }
        played.client.timeScale = 0.02
        try played.delta(4, "four", "five")
        for _ in 0..<3 {
            try played.push(.error(id: try await played.fetch(), code: RemoteProtocol.stateTooLargeCode, message: "too large"))
        }
        try played.push(.state(id: try await played.fetch(), state: Played.state("five")))
        try await played.shows("five")
        try played.delta(0, "five", "six")
        try await played.shows("six")
    }

    @Test func aWorkspaceThatComesAfterItsRequestGaveUpIsShown() async throws {
        let played = try await Played()
        defer { played.close() }
        played.client.timeScale = 0.01
        try played.delta(4, "four", "five")
        let late = try await played.fetch()
        _ = try await played.fetch() // asked again: the first one was given up on
        try played.push(.state(id: late, state: Played.state("five")))
        try await played.shows("five")
        try played.delta(0, "five", "six")
        try await played.shows("six")
    }

    /// A newer host's value this build can't read, in a push and in the answer after it.
    @Test func aWorkspaceItCannotReadIsAskedForUntilItCan() async throws {
        let played = try await Played()
        defer { played.close() }
        // Nothing to do with the workspace: what is held stays good.
        try played.host.sendRaw(Data(#"{"type":"somethingNewer"}"#.utf8) + Data([0x0A]))
        try played.delta(0, "one", "two")
        try await played.shows("two")

        played.client.timeScale = 0.01
        try played.host.sendRaw(Data(#"{"type":"stateDelta","base":1,"sequence":2,"delta":{"agents":{"set":[{"status":"newer"}]}}}"#.utf8) + Data([0x0A]))
        let unread = try await played.fetch()
        try played.host.sendRaw(Data(#"{"type":"state","id":\#(unread),"state":{"agents":[{"status":"newer"}]}}"#.utf8) + Data([0x0A]))
        try played.push(.state(id: try await played.fetch(), state: Played.state("three")))
        try await played.shows("three")
    }

    /// A whole push is as good as the answer: the deltas after it are used while the answer is still out.
    @Test func aWholePushEndsTheWaitForTheWorkspace() async throws {
        let played = try await Played()
        defer { played.close() }
        try played.delta(4, "four", "five")
        let asked = try await played.fetch()
        try played.push(.stateChanged(state: Played.state("six")))
        try played.delta(0, "six", "seven")
        try await played.shows("seven")
        try played.push(.state(id: asked, state: Played.state("seven")))
        try played.delta(0, "seven", "eight")
        try await played.shows("eight")
    }
}
