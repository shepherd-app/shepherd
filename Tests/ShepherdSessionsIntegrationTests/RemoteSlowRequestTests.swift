import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import ShepherdTestSupport

/// A request that waits on slow work on the host outlasts the usual limit without costing the connection, and a dead
/// link is still found as fast as by any other request. The host is the other end of a peer channel; the client's
/// waits are scaled to a tenth.
@Suite("Remote slow requests", .integrationTimeLimit)
struct RemoteSlowRequestTests {
    static let scale = 0.1

    private static func client(_ host: SlowHost) -> RemoteHostClient {
        let client = RemoteHostClient(peerChannel: host, hostID: UUID(), capabilities: [
            RemoteProtocol.nativeThreadCapability, RemoteProtocol.nativeThreadV2Capability, RemoteProtocol.skillsCapability,
            RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostExtensionsCapability, RemoteProtocol.hostConfigCapability,
            RemoteProtocol.harnessAccountsCapability, RemoteProtocol.usageDashboardCapability,
            RemoteProtocol.logicalProjectRuntimeCapability, Capability.projectUsage.rawValue,
        ])
        client.timeScale = scale
        host.client = client
        return client
    }

    /// Longer than the usual limit and than the 15 s a thread's request gets.
    private static let slow = RemoteHostClient.requestTimeout * 1.7

    @Test func aSlowModelListingKeepsTheConnection() async throws {
        // The host's worst case: each harness's own limit, one after another (pi 20 s, Kestrel 15 s, Muse Code 10 s).
        let host = SlowHost(after: 45) { .models(id: $0, models: ["a/b"], defaultModel: nil) }
        let client = Self.client(host)
        #expect(try await client.listModels().models == ["a/b"])
        #expect(host.closed == nil)
        #expect(host.probes > 0, "the host was asked whether it is still there")
    }

    @Test func aSlowModelChangeKeepsTheConnection() async throws {
        let operation = UUID()
        let host = SlowHost(after: Self.slow) { .nativeThread(id: $0, result: .accepted(operationID: operation)) }
        let client = Self.client(host)
        let change = NativeThreadRequest.setModel(expectedSessionID: "s", generation: "g", operationID: operation, model: "a/b")
        #expect(try await client.nativeThread(agentID: AgentID(), request: change) == .accepted(operationID: operation))
        #expect(host.closed == nil)
    }

    @Test func aSlowSkillsReadKeepsTheConnection() async throws {
        let host = SlowHost(after: Self.slow) { .skills(id: $0, result: .skills(SkillsSnapshot(directory: "/skills"))) }
        let client = Self.client(host)
        _ = try await client.skills()
        #expect(host.closed == nil)
    }

    /// A host's first read of usage since it started goes through every conversation it holds.
    @Test func aSlowUsageReadKeepsTheConnection() async throws {
        let dashboard = UsageDashboard(period: .month, measuredAt: 1)
        let host = SlowHost(after: Self.slow) { .usage(id: $0, result: .dashboard(dashboard)) }
        let client = Self.client(host)
        #expect(try await client.usage(.dashboard(.init(period: .month, timeZone: "UTC", secondsFromGMT: 0))) == .dashboard(dashboard))
        #expect(host.closed == nil)
        #expect(host.probes > 0, "the host was asked whether it is still there")
    }

    @Test func aSlowProjectUsageReadKeepsTheConnection() async throws {
        var project = Project(name: "Checkout")
        project.usage = ProjectUsage(measuredAt: 1)
        let answer = project
        let host = SlowHost(after: Self.slow) { .logicalProjectRuntime(id: $0, result: .project(answer)) }
        let client = Self.client(host)
        let result = try await client.projectRuntime(.action(projectID: ProjectID(), expectedRevision: 1, request: .usage))
        #expect(result == .project(answer))
        #expect(host.closed == nil)
    }

    @Test(arguments: [RemoteHostInventoryRequest.providers, .extensions, .harnessAccounts(harness: "muse")])
    func aSlowSettingsReadKeepsTheConnection(request: RemoteHostInventoryRequest) async throws {
        let host = SlowHost(after: Self.slow) { .hostInventory(id: $0, result: .providers([])) }
        let client = Self.client(host)
        _ = try await client.hostInventory(request)
        #expect(host.closed == nil)
    }

    @Test(arguments: [
        RemoteHostConfigRequest.mcpSignOut(name: "a"), .mcpSetExposure(name: "a", exposure: .direct),
        .mcpSetTools(name: "a", tools: nil), .mcpRemove(name: "a"), .providerSignOut(provider: "a"),
        .extensionSetEnabled(destination: "a", on: false), .extensionRemove(destination: "a"),
    ])
    func aSlowSettingsChangeKeepsTheConnection(request: RemoteHostConfigRequest) async throws {
        let host = SlowHost(after: Self.slow) { .hostConfig(id: $0, result: .providers([])) }
        let client = Self.client(host)
        _ = try await client.hostConfig(request)
        #expect(host.closed == nil)
    }

    @Test func aSlowNewThreadIsNotReportedAsFailed() async throws {
        let agent = AgentID()
        let host = SlowHost(after: Self.slow) { .agentCreated(id: $0, agentID: agent) }
        let client = Self.client(host)
        let thread = RemoteThreadStart(spaceID: SpaceID(), cwd: "/tmp", thinking: .off, agentID: agent)
        #expect(try await client.startThread(thread) == agent)
    }

    /// The host answers once any checkout is made, which may take minutes: past 120 s the start is still under way.
    @Test func aSlowNewAgentOnACheckoutKeepsTheConnection() async throws {
        let agent = AgentID()
        // Scaled as the host's reply is (`scale`): 4.5 s, past the old limit of 3.6 s at this client's scale.
        let host = SlowHost(after: 45) { .agentCreated(id: $0, agentID: agent) }
        let client = Self.client(host)
        client.timeScale = 0.03
        #expect(try await client.createAgent(spaceID: SpaceID(), cwd: "/tmp", model: nil, thinking: nil, initialPrompt: nil) == agent)
        #expect(host.closed == nil)
    }

    @Test func aProbeStillOutWhenTheAnswerArrivesDoesNotEndTheConnection() async throws {
        let host = SlowHost(after: 5, answersProbes: false) { .models(id: $0, models: [], defaultModel: nil) }
        let client = Self.client(host)
        _ = try await client.listModels()
        // Returns once the probe is given up: cancelled with its request, not left to time out.
        await client.waitUntilIdle()
        #expect(host.probes > 0)
        #expect(host.closed == nil)
    }

    @Test func aDeadLinkIsStillFoundAtTheUsualLimit() async throws {
        let host = SlowHost(after: nil) { .ok(id: $0) }
        let client = Self.client(host)
        let began = ContinuousClock.now
        await #expect(throws: RemoteHostClientError.self) { _ = try await client.listModels() }
        #expect(ContinuousClock.now - began < .seconds(RemoteHostClient.requestTimeout * Self.scale * 2))
        // The waiting request is failed just before the channel is closed.
        try await eventually("the link to be closed") { host.closed != nil }
    }
}

/// Answers the slow request after `after` (seconds before scaling) and every probe at once, unless told not to; with no
/// `after` it answers nothing, as a dead link does.
private final class SlowHost: RemoteHostClientPeerChannel, @unchecked Sendable {
    private let lock = NSLock()
    private let after: TimeInterval?
    private let reply: @Sendable (Int) -> RemoteReply
    private let answersProbes: Bool
    private var asked = 0
    private var reason: String?
    weak var client: RemoteHostClient?
    var probes: Int { lock.withLock { asked } }
    var closed: String? { lock.withLock { reason } }

    init(after: TimeInterval?, answersProbes: Bool = true, reply: @escaping @Sendable (Int) -> RemoteReply) {
        self.after = after
        self.answersProbes = answersProbes
        self.reply = reply
    }

    func send(callID: Int, request: RemoteRequest) -> Bool {
        if case .fleetIdentify = request {
            lock.withLock { asked += 1 }
            if after != nil, answersProbes {
                client?.receivePeerAnswer(id: callID, reply: .fleetIdentity(id: callID, hostID: UUID(), name: "Mac", build: nil, fleetEnabled: true))
            }
        } else if let after {
            DispatchQueue.global().asyncAfter(deadline: .now() + after * RemoteSlowRequestTests.scale) { [client, reply] in
                client?.receivePeerAnswer(id: callID, reply: reply(callID))
            }
        }
        return true
    }

    func close(reason: String) { lock.withLock { self.reason = reason } }
}
