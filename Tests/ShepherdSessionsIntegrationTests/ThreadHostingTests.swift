import CoreGraphics
import Foundation
import ImageIO
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Threads and terminals served by `SessionServer` with no app (`serveThreads`), to the app as
/// a client over `host.sock`: a new thread, its actions, a dormant thread started by opening it,
/// and its terminals (open, start, rename, read, close).
@Suite("Threads hosted by the server", .mainActorExclusive)
@MainActor
struct ThreadHostingTests {
    private func host(threadsStartThreads: Bool = false, worktreeBaseMode: WorktreeBaseMode = .head,
                      fetch: Bool = false, pi: PiSetup = .app) throws -> (ScratchServer, path: String, token: String) {
        let h = try ScratchServer(pi: pi)
        h.server.serveStubThreads(threadsStartThreads: threadsStartThreads, worktreeBaseMode: worktreeBaseMode, worktreeFetchBeforeCreate: fetch)
        let path = h.dir.appendingPathComponent("h.sock").path
        let tokenURL = h.dir.appendingPathComponent("remote-token")
        try h.server.startLocalListener(path: path, tokenURL: tokenURL)
        return (h, path, try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func connect(_ path: String, _ token: String) async throws -> RemoteHostClient {
        let client = RemoteHostClient(localSocket: path)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        return client
    }

    @Test func theAppStartsRenamesAndDeletesAThread() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }

        let options = try await client.creationOptions(spaceID: space.id, cwd: nil, fetchFirst: nil)
        #expect(options.model == "stub/model-a" && options.thinking == .medium)
        let id = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: "Check the build")
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        #expect(agent.spaceID == space.id)
        try await eventuallyOnMain("the stub pi to launch") { StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue } }
        // A thread's commands get the person's environment (`CommandEnvironment`), from a private file.
        let script = StubPi.launches().first { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }?.env[CommandEnvironment.key] ?? ""
        #expect(script.hasSuffix("/command-environment/environment.sh"))
        let mode = try FileManager.default.attributesOfItem(atPath: script)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        try await client.agentAction(agentID: id, action: .rename(name: "Build check"))
        #expect(h.server.state.agents.first { $0.id == id }?.name == "Build check")
        await #expect(throws: RemoteHostClientError.self, "no such space") { try await client.agentAction(agentID: id, action: .move(spaceID: SpaceID())) }
        try await client.agentAction(agentID: id, action: .deleteKeepingWorktree)
        #expect(!h.server.state.agents.contains { $0.id == id })
    }

    /// The conversation a new thread resumes names files in a harness's home.
    @Test func aConversationIdThatIsAPathStartsNoThread() async throws {
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }

        var start = RemoteThreadStart(spaceID: space.id, cwd: space.path, agentID: AgentID())
        start.piSessionID = "../../decoy"
        await #expect { _ = try await client.startThread(start) } throws: {
            if case RemoteHostClientError.rejected("invalid", _) = $0 { true } else { false }
        }
        #expect(h.server.state.agents.isEmpty)
    }

    /// Another Mac starts a thread with no space here: an empty space id, as This Mac's own No space, in a folder of its own.
    @Test func aClientStartsAThreadWithNoSpace() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let client = try await connect(path, token)
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.createAgentNoSpaceCapability))

        let options = try await client.creationOptions(spaceID: SpaceID(rawValue: ""), cwd: nil, fetchFirst: nil)
        #expect(options.model == "stub/model-a" && options.base.isEmpty)
        await #expect(throws: RemoteHostClientError.self, "no repository to branch") {
            try await client.createAgent(spaceID: SpaceID(rawValue: ""), cwd: nil, model: nil, thinking: nil, initialPrompt: "x",
                                         worktreeBranch: "worktree/x")
        }
        let id = try await client.createAgent(spaceID: SpaceID(rawValue: ""), cwd: "/etc", model: nil, thinking: nil, initialPrompt: "Look around")
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        let space = try #require(h.server.state.spaces.first { $0.id == agent.spaceID })
        #expect(space.holdsThreads)
        let cwd = h.server.state.tabs.first { $0.id == agent.tabID }?.layout.leaves.first?.cwd
        #expect(cwd?.hasSuffix("/threads/\(id.rawValue)") == true)
        try await eventuallyOnMain("the stub pi to launch") { StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue } }
    }

    /// The New thread page on this Mac: images over one frame are compressed to fit, not sent as they are (which ends the
    /// connection).
    @Test func theAppStartsAThreadWithImagesOverOneFrame() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        let image = NativeImage(mimeType: "image/png", data: try Self.noise())
        #expect(image.data.count > NDJSON.maxPayloadBytes * 3 / 4 && image.data.count <= NativeImage.maxBytes)

        let id = AgentID()
        let started = try await client.startThread(RemoteThreadStart(
            spaceID: space.id, cwd: space.path, initialPrompt: "Match this", initialImages: [image], agentID: id))
        #expect(started == id && h.server.state.agents.contains { $0.id == id })
    }

    /// Random pixels, which PNG can't shrink.
    private static func noise() throws -> Data {
        let width = 800, height = 400
        let pixels = (0..<(width * height * 4)).map { _ in UInt8.random(in: .min ... .max) }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func mcpSetupRelaysOnlyTheBoundThreadDraftAndResolvesItsOwningSpace() async throws {
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "scratch-space", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "requester", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        try await h.server.addAgent(agent, withTab: tab)
        let childPane = LeafPane(cwd: space.path)
        let childTab = ShepherdCore.Tab(spaceID: space.id, order: 1, layout: .leaf(childPane))
        var child = Agent(name: "child", spaceID: space.id, tabID: childTab.id, paneID: childPane.id, nameIsFinal: true)
        child.startedBy = StartedBy(agentID: agent.id, agentTitle: agent.name, at: 1, depth: 1)
        try await h.server.addAgent(child, withTab: childTab)
        h.server.extensionPeerCheck = { id, _ in id == agent.id || id == child.id }
        let configFile = h.dir.appendingPathComponent("scratch-global-mcp.json")
        h.server.mcpConfigFile = MCPConfigFile(url: configFile)

        let app = try await connect(path, token)
        defer { app.disconnect() }
        var proposals = [MCPSetupProposal]()
        var heldToken: Int?
        var cancelledToken: Int?
        app.onAppRelay = { [weak app] relayToken, job in
            switch job {
            case .mcpSetup(let proposal):
                proposals.append(proposal)
                if proposal.draft.name == "changed-config" {
                    do {
                        let original = try JSONSerialization.data(withJSONObject: ["mcpServers": ["changed-config": ["command": "fixture-mcp"]]])
                        try original.write(to: configFile)
                        guard case .document(let document) = MCPConfigFile(url: configFile).read(),
                              let entry = document.server(proposal.draft.name) else {
                            app?.appRelayAnswer(token: relayToken, result: .failed(code: "fixture_read", message: "scratch save could not be read"))
                            return
                        }
                        let signature = MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                                      name: entry.name, entry: entry.json)
                        let changed = try JSONSerialization.data(withJSONObject: ["mcpServers": ["changed-config": ["command": "changed-fixture-mcp"]]])
                        try changed.write(to: configFile)
                        app?.appRelayAnswer(token: relayToken, result: .mcpSetup(
                            outcome: .saved, config: .init(name: entry.name, signature: signature)))
                    } catch {
                        app?.appRelayAnswer(token: relayToken, result: .failed(code: "fixture_write", message: "scratch save failed"))
                    }
                    return
                }
                if proposal.draft.name.hasPrefix("hold") { heldToken = relayToken; return }
                if proposal.draft.name == "cancel-me" { cancelledToken = relayToken; return }
                if proposal.draft.name == "dismiss-me" {
                    app?.appRelayAnswer(token: relayToken, result: .mcpSetup(outcome: .dismissed))
                    return
                }
                app?.appRelayAnswer(token: relayToken, result: .mcpSetup(outcome: .saved))
            case .mcpSetupCancelled(let proposalID):
                if let proposal = proposals.first(where: { $0.id == proposalID }), proposal.draft.name == "cancel-me",
                   let cancelledToken {
                    app?.appRelayAnswer(token: cancelledToken, result: .mcpSetup(outcome: .cancelled))
                    app?.appRelayAnswer(token: relayToken, result: .done(text: "cancelled"))
                } else {
                    app?.appRelayAnswer(token: relayToken, result: .done(text: "cancelled"))
                }
            default:
                app?.appRelayAnswer(token: relayToken, result: .done(text: "unexpected"))
            }
        }
        let pi = try ExtensionClient(path: h.socketPath)
        defer { pi.closeConnection() }

        let marker = h.dir.appendingPathComponent("must-not-run")
        let command = h.dir.appendingPathComponent("proposal-only-command")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        try pi.send(.mcpSetup(id: 1, agentID: agent.id,
                             request: MCPSetupDraft(name: "fixture-server", destination: .owningSpace,
                                                    command: command.path, args: ["--fixture"])))
        guard case .mcpSetup(1, let scope, .saved) = try await pi.reply() else { Issue.record("setup was not answered with its saved outcome"); return }
        #expect(scope == .space(space.id, name: space.name))
        #expect(proposals.first?.agentID == agent.id && proposals.first?.draft.command == command.path)
        #expect(proposals.first?.ownerSpaceID == space.id && proposals.first?.sessionID == nil)
        #expect(proposals.first?.draft.args == ["--fixture"])
        #expect(!FileManager.default.fileExists(atPath: marker.path), "proposing a command does not execute it")

        try pi.send(.mcpSetup(id: 13, agentID: agent.id,
                             request: MCPSetupDraft(name: "dismiss-me", destination: .owningSpace, command: command.path)))
        guard case .mcpSetup(13, _, .dismissed) = try await pi.reply() else { Issue.record("dismiss did not return a sanitized outcome"); return }
        #expect(!FileManager.default.fileExists(atPath: space.path + "/.shepherd/mcp.json"), "dismissal does not write the space config")

        try pi.send(.mcpSetup(id: 14, agentID: agent.id,
                             request: MCPSetupDraft(name: "changed-config", destination: .global, command: "fixture-mcp")))
        guard case .error(14, "stale_request", _) = try await pi.reply() else {
            Issue.record("a changed saved MCP entry was allowed to refresh the requester")
            return
        }
        let refreshWasNotQueued = await h.server.enqueueValue { @Sendable in h.server.pendingMCPRefreshes[agent.id] == nil }
        #expect(refreshWasNotQueued, "a stale config receipt does not enqueue a refresh")
        let proposalsAfterUserDecisions = proposals.count

        try pi.send(.mcpSetup(id: 2, agentID: agent.id,
                             request: MCPSetupDraft(name: "credential-arg", destination: .global,
                                                    command: "fixture-mcp", args: ["--api-key", "fixture-secret"])))
        guard case .error(2, "invalid_command", _) = try await pi.reply() else { Issue.record("credential arguments were not rejected"); return }
        try pi.send(.mcpSetup(id: 3, agentID: agent.id,
                             request: MCPSetupDraft(name: "credential-header", destination: .global,
                                                    command: "fixture-mcp", args: ["--header", "Authorization: Bearer fixture-secret"])))
        guard case .error(3, "invalid_command", _) = try await pi.reply() else { Issue.record("header credentials in arguments were not rejected"); return }
        try pi.send(.mcpSetup(id: 10, agentID: agent.id,
                             request: MCPSetupDraft(name: "credential-env", destination: .global,
                                                    command: "fixture-mcp", args: ["TOKEN=fixture-secret"])))
        guard case .error(10, "invalid_command", _) = try await pi.reply() else { Issue.record("environment assignments in arguments were not rejected"); return }
        try pi.send(.mcpSetup(id: 11, agentID: agent.id,
                             request: MCPSetupDraft(name: "credential-command", destination: .global,
                                                    command: "curl --header 'Authorization: Bearer fixture-secret'")))
        guard case .error(11, "invalid_command", _) = try await pi.reply() else { Issue.record("credential flags embedded in the command were not rejected"); return }
        try pi.send(.mcpSetup(id: 8, agentID: agent.id,
                             request: MCPSetupDraft(name: "bad-url", destination: .global, url: "https://user:pass@example.invalid/mcp")))
        guard case .error(8, "invalid_url", _) = try await pi.reply() else { Issue.record("credential URL was not rejected"); return }
        try pi.send(.mcpSetup(id: 9, agentID: AgentID(rawValue: "someone-else"),
                             request: MCPSetupDraft(name: "spoof", destination: .global, command: "fixture-mcp")))
        guard case .error(9, "wrong_process", _) = try await pi.reply() else { Issue.record("unbound agent identity was accepted"); return }
        #expect(proposals.count == proposalsAfterUserDecisions, "rejected proposals never reach the app")
        let childClient = try ExtensionClient(path: h.socketPath)
        defer { childClient.closeConnection() }
        try childClient.send(.helloAgent(agentID: child.id))
        try childClient.send(.mcpSetup(id: 1, agentID: child.id,
                                       request: MCPSetupDraft(name: "child-proposal", destination: .global, command: "fixture-mcp")))
        guard case .error(1, "not_interactive", _) = try await childClient.reply() else { Issue.record("a spawned child was allowed to request global setup"); return }

        try pi.send(.mcpSetup(id: 4, agentID: agent.id,
                             request: MCPSetupDraft(name: "hold", destination: .global, command: "fixture-mcp")))
        try await eventuallyOnMain("pending MCP review reaches the app") { heldToken != nil }
        try pi.send(.mcpSetup(id: 4, agentID: agent.id,
                             request: MCPSetupDraft(name: "duplicate", destination: .global, command: "fixture-mcp")))
        guard case .error(4, "duplicate_request", _) = try await pi.reply() else { Issue.record("duplicate request was accepted"); return }
        if let heldToken { app.appRelayAnswer(token: heldToken, result: .mcpSetup(outcome: .saved)) }
        guard case .mcpSetup(4, _, .saved) = try await pi.reply() else { Issue.record("the original request did not complete"); return }

        try pi.send(.mcpSetup(id: 5, agentID: agent.id,
                             request: MCPSetupDraft(name: "cancel-me", destination: .global, command: "fixture-mcp")))
        try await eventuallyOnMain("cancellable MCP review reaches the app") { cancelledToken != nil }
        try pi.send(.cancelAgentRequest(id: 5, agentID: agent.id))
        guard case .mcpSetup(5, _, .cancelled) = try await pi.reply() else { Issue.record("cancellation did not dismiss the review"); return }
        #expect(!FileManager.default.fileExists(atPath: space.path + "/.shepherd/mcp.json"), "cancellation does not write the space config")

        heldToken = nil
        try pi.send(.mcpSetup(id: 6, agentID: agent.id,
                             request: MCPSetupDraft(name: "hold-scope", destination: .owningSpace, command: "fixture-mcp")))
        try await eventuallyOnMain("scoped MCP review reaches the app") { heldToken != nil }
        var hiddenSpace = try #require(h.server.state.spaces.first { $0.id == space.id })
        hiddenSpace.hidden = true
        try await h.server.updateSpace(hiddenSpace)
        if let heldToken { app.appRelayAnswer(token: heldToken, result: .mcpSetup(outcome: .saved)) }
        guard case .error(6, "stale_request", _) = try await pi.reply() else { Issue.record("moved thread's stale scope was accepted"); return }
        hiddenSpace.hidden = false
        try await h.server.updateSpace(hiddenSpace)

        heldToken = nil
        try pi.send(.mcpSetup(id: 12, agentID: agent.id,
                             request: MCPSetupDraft(name: "hold-disconnect", destination: .global, command: "fixture-mcp")))
        try await eventuallyOnMain("pending MCP review reaches the app before disconnect") { heldToken != nil }
        app.disconnect()
        guard case .error(12, "review_unavailable", _) = try await pi.reply() else { Issue.record("an app disconnect did not release its pending setup request"); return }
        let oldApp = RemoteHostClient(localSocket: path)
        defer { oldApp.disconnect() }
        _ = try await oldApp.connect(host: "", port: 0, token: token, clientName: "older Shepherd",
                                     capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.mcpSetupCapability })
        let proposalCount = proposals.count
        try pi.send(.mcpSetup(id: 7, agentID: agent.id,
                             request: MCPSetupDraft(name: "old-client", destination: .global, command: "fixture-mcp")))
        let reply = try await pi.reply()
        guard case .error(7, "review_unavailable", _) = reply else { Issue.record("old client result: \(reply)"); return }
        #expect(proposals.count == proposalCount, "an old app never receives the proposal")
    }

    /// Done is the host's: a finished thread opened on the iPhone (over TCP) leaves the Mac's Done (its app over
    /// host.sock), and the host keeps what was seen. A later completion is unseen everywhere again.
    @Test func openingAFinishedThreadOnOneDeviceClearsDoneOnTheOther() async throws {
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        let agents = ["finished", "other"].map { name in
            let pane = LeafPane(cwd: h.dir.path, agentID: AgentID())
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            return (Agent(id: pane.agentID!, name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id), tab)
        }
        try await h.server.putState(ShepherdState(spaces: [space], tabs: agents.map(\.1), agents: agents.map(\.0)))
        let finished = agents[0].0.id, other = agents[1].0.id
        let mac = try await connect(path, token)
        defer { mac.disconnect() }
        let remoteTokenURL = h.dir.appendingPathComponent("remote-token")
        let port = try h.server.startRemoteListener(port: 0, tokenURL: remoteTokenURL)
        let remoteToken = try String(contentsOf: remoteTokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = RemoteHostClient()
        _ = try await phone.connect(host: "127.0.0.1", port: port, token: remoteToken, clientName: "iPhone")
        defer { phone.disconnect() }
        #expect(phone.capabilities.contains(RemoteProtocol.completionSeenCapability))
        let macState = Locked(ShepherdState()), phoneState = Locked(ShepherdState())
        mac.onStateChanged = { state in macState.withValue { $0 = state } }
        phone.onStateChanged = { state in phoneState.withValue { $0 = state } }
        let hostID = UUID()
        func done(_ sidebar: inout FleetSidebarState, _ state: ShepherdState) -> [AgentID] {
            let hosts = [FleetHost(id: hostID, name: "studio", address: "", port: 0, phase: .connected, state: state)]
            sidebar.reconcile(hosts, sessions: [:])
            return sidebar.groups(FleetModel(hosts: hosts, digests: [:])).done.map(\.ref.agent)
        }

        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: finished, status: .working))
        try reporter.send(.setAgentStatus(agentID: finished, status: .done))
        var macSidebar = FleetSidebarState(), phoneSidebar = FleetSidebarState()
        try await eventuallyOnMain("both devices to list it in Done") {
            done(&macSidebar, macState.current) == [finished] && done(&phoneSidebar, phoneState.current) == [finished]
        }

        // The phone opens it, then another thread: the completion it read is seen.
        phoneSidebar.select(FleetRef(host: hostID, agent: finished))
        let marks = phoneSidebar.select(FleetRef(host: hostID, agent: other))
        #expect(marks.count == 1)
        for (ref, stamp) in marks { try await phone.agentAction(agentID: ref.agent, action: .markSeen(upTo: stamp)) }
        try await eventuallyOnMain("the Mac's Done to drop it") { done(&macSidebar, macState.current).isEmpty }
        let seen = try #require(h.server.state.agents.first { $0.id == finished })
        #expect(seen.completionSeen == true && seen.seenCompletedAt == seen.completedAt)
        // Negative control: a stale mark never lowers what was seen, and a later completion is unseen everywhere.
        try await phone.agentAction(agentID: finished, action: .markSeen(upTo: 1))
        #expect(h.server.state.agents.first { $0.id == finished }?.seenCompletedAt == seen.seenCompletedAt)
        try reporter.send(.setAgentStatus(agentID: finished, status: .working))
        try await eventuallyOnMain("the next turn") { h.server.state.agents.first { $0.id == finished }?.status == .working }
        try reporter.send(.setAgentStatus(agentID: finished, status: .done))
        try await eventuallyOnMain("the next completion in the Mac's Done") { done(&macSidebar, macState.current) == [finished] }

        // Switching away on the host Mac sends markSeen over the local socket.
        try await eventuallyOnMain("the phone to see the new completion") { done(&phoneSidebar, phoneState.current) == [finished] }
        macSidebar.select(FleetRef(host: hostID, agent: finished))
        let localMarks = macSidebar.select(FleetRef(host: hostID, agent: other))
        #expect(localMarks.count == 1)
        for (ref, stamp) in localMarks { try await mac.agentAction(agentID: ref.agent, action: .markSeen(upTo: stamp)) }
        try await eventuallyOnMain("the phone's Done to drop it") { done(&phoneSidebar, phoneState.current).isEmpty }
        try await mac.agentAction(agentID: other, action: .rename(name: "Still connected"))
        #expect(h.server.state.agents.first { $0.id == other }?.name == "Still connected")
    }

    /// These peer requests probe Pi's current account. A different host
    /// changing the shared test home's settings invalidates an in-flight probe.
    private func peerHost() throws -> ScratchServer {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("peer-launch")
        let pi = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        return try host(pi: pi).0
    }

    /// An agent's agent_* tools on the background host: list its peers, spawn one, delete one.
    /// Before the host served peers they all answered `agent peers unavailable (unsupported)`.
    @Test func anAgentListsSpawnsAndDeletesPeersOnTheHost() async throws {
        let h = try peerHost()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        var agents: [Agent] = []
        for name in ["lead", "worker"] {
            let pane = LeafPane(cwd: space.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: agents.count, layout: .leaf(pane))
            let agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
            try await h.server.addAgent(agent, withTab: tab)
            agents.append(agent)
        }
        let (lead, worker) = (agents[0], agents[1])
        let caller = try ExtensionClient(path: h.socketPath)
        try caller.send(.helloAgent(agentID: lead.id))

        try caller.send(.listAgents(id: 1, agentID: lead.id))
        guard case .agents(1, let peers, _) = try await caller.reply() else { Issue.record("agent_list not served"); return }
        #expect(Set(peers.map(\.id)) == [lead.id, worker.id] && peers.first { $0.isSelf }?.id == lead.id)

        try caller.send(.spawnAgent(id: 2, agentID: lead.id, cwd: space.path, prompt: "Check the build",
                                    model: "claude-fable-5-1", thinking: "low"))
        let reply = try await caller.reply()
        guard case .agents(2, let spawned, _) = reply, let id = spawned.first?.id else {
            Issue.record("agent_spawn not served: \(reply)"); return
        }
        let created = h.server.state.agents.first { $0.id == id }
        #expect(created?.spaceID == space.id)
        // It records the thread that started it, one deeper; nothing else about it changes.
        #expect(created?.startedBy?.agentID == lead.id && created?.startedBy?.depth == 1 && created?.worktreeBranch == nil)
        #expect(created?.startedBy?.asksFirst == false)
        // The pinned model and reasoning level land on the new thread; its defaults are not used.
        #expect(created?.model == "claude-fable-5-1" && created?.thinkingLevel == .low)
        try await eventuallyOnMain("the spawned pi to launch") { StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue } }

        try caller.send(.coordinateAgent(id: 3, agentID: lead.id, targetAgentID: worker.id, request: .init(operation: .delete)))
        guard case .agentResult(3, let result) = try await caller.reply(), result.code == nil else { Issue.record("agent_delete not served"); return }
        #expect(!h.server.state.agents.contains { $0.id == worker.id })
    }

    @Test func agentSpawnReportsOpeningFailureToParent() async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("peer")
        let pi = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let h = try ScratchServer(dir: dir, pi: pi)
        defer { h.stop() }
        h.server.serveStubThreads()
        let space = Space(name: "scratch", path: dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id)
        try await h.server.addAgent(lead, withTab: tab)
        let caller = try ExtensionClient(path: h.socketPath)
        defer { caller.closeConnection() }
        try caller.send(.helloAgent(agentID: lead.id))
        try caller.send(.spawnAgent(id: 1, agentID: lead.id, cwd: space.path, prompt: "refuse"))
        guard case .agents(1, let rows, _) = try await caller.reply(), let row = rows.first else {
            Issue.record("missing spawn result"); return
        }
        guard case .message(_, let text, _) = try await caller.reply() else { Issue.record("no failure notice"); return }
        #expect(text.contains(row.id.rawValue) && text.contains("before retrying"))
        // Refusal is not process death. Never relaunch a live session or resend its opening.
        let child = try #require(h.server.state.agents.first { $0.id == row.id })
        let sid = try #require(h.server.state.tabs.first { $0.id == child.tabID }?.layout.firstLeaf.sessionID)
        #expect(await h.server.sessionInfo(sessionID: sid)?.isAlive == true)
        #expect(StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == row.id.rawValue }.count == 1)

        try caller.send(.spawnAgent(id: 2, agentID: lead.id, cwd: space.path, prompt: "/session-name info done"))
        guard case .agents(2, let commands, _) = try await caller.reply(), let command = commands.first else {
            Issue.record("missing command result"); return
        }
        guard case .message(_, let notice, _) = try await caller.reply() else { Issue.record("no completion notice"); return }
        #expect(notice.contains(command.id.rawValue) && notice.contains("without starting a model turn"))
    }

    @Test func helperFastIsBoundToTheLiveParentAndCurrentDefaults() async throws {
        let (h, _, _) = try host()
        defer { h.stop() }
        // A bound Codex route: the harness reads its listing behind `account/read`, so the host can verify the
        // account binding end to end. Never contact a provider.
        let codex = try StubCodex.install(in: makeScratchDirectory("codex-helper-speed"))
        let adapter = h.dir.appendingPathComponent("adapter")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: adapter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adapter.path)
        h.server.harnesses = [.codex: CodexHarness(home: codex.home,
                                                  discovery: CodexDiscovery(found: .ready(version: "0.154.0", binary: codex.binary)),
                                                  executable: adapter)]
        h.server.setHarnesses(["codex": true])
        let model = "openai/gpt-fixture"
        var tier = ServiceTier.standard
        h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: tier, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let parent = try await PiAgent.launch(on: h)
        let owner = try await parent.ready().piSessionID
        let session = try await parent.thread { @Sendable in $0.session }
        func check(_ sessionID: String, _ requested: String) async throws {
            try await h.server.authorizeChildFast(agentID: parent.agent.id, owner: sessionID, session: session,
                                                   model: "codex:" + requested, cwd: h.dir.path, prompt: "User approved Fast")
        }
        await #expect(throws: AgentStartFailure.self) { try await check(owner, model) }
        tier = .fast
        try await check(owner, model)
        await #expect(throws: HostChildren.Failure.self) { try await check("stale", model) }
        await #expect(throws: AgentStartFailure.self) { try await check(owner, "openai/unlisted") }
        tier = .standard
        await #expect(throws: AgentStartFailure.self) { try await check(owner, model) }
    }

    @Test func helperFastExcludesKestrelRoutesFailClosed() async throws {
        let (h, _, _) = try host()
        defer { h.stop() }
        let model = "openai-codex/gpt-fixture"
        h.server.harnesses = [.kestrel: SpawnHarness(listing: ModelListing(models: [model], defaultModel: model,
                                                                          serviceTiers: [model: ["standard", "fast"]]))]
        h.server.setHarnesses(["kestrel": true])
        var tier = ServiceTier.standard
        h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: tier, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let parent = try await PiAgent.launch(on: h)
        let owner = try await parent.ready().piSessionID
        let session = try await parent.thread { @Sendable in $0.session }
        // No binding the host can verify: refused before any approval, even with a Fast default and a listing
        // that offers Fast.
        for requested in [model, "openai-codex/unlisted"] {
            for next in [ServiceTier.standard, .fast] {
                tier = next
                await #expect(throws: AgentStartFailure.self) {
                    try await h.server.authorizeChildFast(agentID: parent.agent.id, owner: owner, session: session,
                                                           model: "kestrel:" + requested, cwd: h.dir.path, prompt: "User approved Fast")
                }
            }
        }
    }

    private func kestrelSpeedFixture(_ h: ScratchServer) throws -> URL {
        let script = h.dir.appendingPathComponent("fixture")
        try """
            #!/bin/sh
            if [ "$1" = --list-models ]; then
              echo '{"models":[{"provider":"openai","id":"gpt-fixture","serviceTiers":["standard","fast"]},{"provider":"openai","id":"plain"}]}'
              exit 0
            fi
            printf '%s\\n' "$@" > "$0.args"
            exec /bin/sleep 30
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let engine = KestrelEngine(command: [script.path], home: h.dir.appendingPathComponent("kestrel"))
        h.server.harnesses[.kestrel] = KestrelHarness(engine)
        return script
    }

    private func codexSpeedFixture(_ h: ScratchServer) throws -> (codex: StubCodex, adapter: URL) {
        let codex = try StubCodex.install(in: makeScratchDirectory("codex-speed"))
        let adapter = h.dir.appendingPathComponent("adapter")
        try """
            #!/bin/sh
            env > "$0.env"
            exec /bin/sleep 30
            """.write(to: adapter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adapter.path)
        h.server.harnesses[.codex] = CodexHarness(home: codex.home,
                                                  discovery: CodexDiscovery(found: .ready(version: "0.154.0", binary: codex.binary)),
                                                  executable: adapter)
        return (codex, adapter)
    }

    /// Explicit orchestrator Fast excludes Kestrel fail-closed before any approval, even when Kestrel offers Fast and
    /// even when the user's new-thread default is Fast. Omitted and standard speeds still ride Kestrel normally.
    @Test func orchestratorFastExcludesKestrelRoutesFailClosed() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let args = try kestrelSpeedFixture(h).appendingPathExtension("args")
        h.server.setHarnesses(["kestrel": true])
        let model = "kestrel:openai-codex/gpt-fixture"
        var tier = ServiceTier.standard
        let hosting = ThreadHosting(defaults: {
            .init(model: model, thinking: .medium, serviceTier: tier, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        h.server.serveThreads(hosting)
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.orchestrator = OrchestratorLead()
        lead.serviceTier = .fast
        try await h.server.addAgent(lead, withTab: tab)
        h.server.serveOrchestrators(hosting)
        let create = try #require(h.server.onRemoteCreateAgent)
        var requests = [RemoteCreateAgentRequest]()
        h.server.onRemoteCreateAgent = { request, completion in
            requests.append(request)
            create(request, completion)
        }
        let desk = try #require(h.server.orchestratorDesk)
        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            app?.appRelayAnswer(token: token, result: .done(text: "approve_fast"))
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])
        let fast = OrchestratorCall.Dispatch(title: "Fast", brief: "Person approved", kind: .research, thinking: .high, speed: .fast)
        let normal = OrchestratorCall.Dispatch(title: "Normal", brief: "Second", kind: .research, speed: .standard)
        func refused(_ work: [OrchestratorCall.Dispatch]) async throws {
            let agents = h.server.state.agents.count
            let requestCount = requests.count
            let workCount = h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.count ?? 0
            do {
                _ = try await desk.perform(.dispatch(work: work), from: lead.id)
                Issue.record("Unexpectedly dispatched")
            } catch is AgentStartFailure {} catch is OrchestratorRefusal {}
            #expect(h.server.state.agents.count == agents)
            #expect(requests.count == requestCount)
            #expect((h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.count ?? 0) == workCount)
            #expect(!FileManager.default.fileExists(atPath: args.path))
        }
        try await refused([fast])
        try await refused([normal, fast])
        try await refused([.init(title: "Named Kestrel", brief: "B", kind: .research, model: model, speed: .fast)])
        tier = .fast
        try await refused([fast])
        #expect(questions.isEmpty)

        func launch(_ work: OrchestratorCall.Dispatch, expected: ServiceTier) async throws {
            _ = try await desk.perform(.dispatch(work: [work]), from: lead.id)
            try await eventuallyOnMain("the Kestrel worker launch") {
                let item = h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.last
                // Fixture harnesses never run a turn, so the claim never confirms: the launch is the process itself.
                return item?.threadID != nil && (try? String(contentsOf: args, encoding: .utf8))?.contains("gpt-fixture") == true
            }
            let request = try #require(requests.last)
            #expect(request.serviceTier == work.speed)
            let command = try String(contentsOf: args, encoding: .utf8)
            #expect(command.contains("--speed\nfast\n") == (expected == .fast))
            let record = try #require(h.server.state.agents.first { $0.id == lead.id }?.orchestrator)
            let item = try #require(record.work.last)
            #expect(item.speed == work.speed)
            #expect(h.server.state.agents.first { $0.id == item.threadID }?.serviceTier == expected)
            try FileManager.default.removeItem(at: args)
        }
        try await launch(normal, expected: .standard)
        try await launch(.init(title: "Default", brief: "Rides user Fast default", kind: .research), expected: .fast)
        #expect(questions.isEmpty)
    }

    @Test func orchestratorSpeedIsAtomicAndScopedToTheFirstLaunch() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let (codex, adapter) = try codexSpeedFixture(h)
        let kestrelArgs = try kestrelSpeedFixture(h).appendingPathExtension("args")
        h.server.setHarnesses(["codex": true, "kestrel": true])
        let launched = adapter.appendingPathExtension("env")
        let model = "codex:openai/gpt-fixture"
        var tier = ServiceTier.standard
        let hosting = ThreadHosting(defaults: {
            .init(model: model, thinking: .medium, serviceTier: tier, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        h.server.serveThreads(hosting)
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.orchestrator = OrchestratorLead()
        lead.serviceTier = .fast
        try await h.server.addAgent(lead, withTab: tab)
        h.server.serveOrchestrators(hosting)
        let create = try #require(h.server.onRemoteCreateAgent)
        var requests = [RemoteCreateAgentRequest]()
        h.server.onRemoteCreateAgent = { request, completion in
            requests.append(request)
            create(request, completion)
        }
        let desk = try #require(h.server.orchestratorDesk)
        let fast = OrchestratorCall.Dispatch(title: "Fast", brief: "Person approved", kind: .research, thinking: .high, speed: .fast)
        let normal = OrchestratorCall.Dispatch(title: "Normal", brief: "Second", kind: .research, speed: .standard)
        func refused(_ work: [OrchestratorCall.Dispatch]) async throws {
            let agents = h.server.state.agents.count
            let requestCount = requests.count
            let workCount = h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.count ?? 0
            do {
                _ = try await desk.perform(.dispatch(work: work), from: lead.id)
                Issue.record("Unexpectedly dispatched")
            } catch is AgentStartFailure {} catch is OrchestratorRefusal {}
            #expect(h.server.state.agents.count == agents)
            #expect(requests.count == requestCount)
            #expect((h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.count ?? 0) == workCount)
            #expect(!FileManager.default.fileExists(atPath: launched.path))
            #expect(!FileManager.default.fileExists(atPath: kestrelArgs.path))
        }
        try await refused([normal, fast])
        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            app?.appRelayAnswer(token: token, result: .done(text: questions.count == 1 ? "approve_fast" : "cancel"))
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])
        try await refused([fast, .init(title: "Invalid", brief: "B", after: ["W999"])])
        try await refused([fast, .init(title: "Kestrel", brief: "B", model: "kestrel:openai-codex/gpt-fixture", speed: .fast)])
        try await refused([fast, .init(title: "Unsupported", brief: "B", model: "codex:openai/gpt-image-1", speed: .fast)])
        #expect(questions.isEmpty)
        func launch(_ work: OrchestratorCall.Dispatch, expected: ServiceTier, requireFast: Bool = false) async throws {
            _ = try await desk.perform(.dispatch(work: [work]), from: lead.id)
            try await eventuallyOnMain("the worker's first launch") {
                let item = h.server.state.agents.first { $0.id == lead.id }?.orchestrator?.work.last
                // The process file can appear before its create callback returns and records the admitted model.
                return item?.threadID != nil && item?.model == model
                    && (try? String(contentsOf: launched, encoding: .utf8))?.contains("SHEPHERD_AGENT_ID=") == true
            }
            let request = try #require(requests.last)
            #expect(request.serviceTier == work.speed)
            #expect(request.thinking == (work.thinking ?? .medium))
            #expect(request.thinkingPicked == (work.thinking != nil))
            #expect(request.initialPrompt?.hasPrefix(work.brief) == true)
            let env = try String(contentsOf: launched, encoding: .utf8)
            #expect(env.contains("SHEPHERD_CODEX_SERVICE_TIER=\(expected.rawValue)\n"))
            #expect(env.contains("SHEPHERD_CODEX_REQUIRE_FAST=1\n") == requireFast)
            let record = try #require(h.server.state.agents.first { $0.id == lead.id }?.orchestrator)
            let item = try #require(record.work.last)
            #expect(item.speed == work.speed)
            #expect(item.model == model)
            #expect(h.server.state.agents.first { $0.id == item.threadID }?.serviceTier == expected)
            try FileManager.default.removeItem(at: launched)
        }
        try await launch(fast, expected: .fast, requireFast: true)
        let prompt = try #require(requests.first?.initialPrompt)
        #expect(questions == [.confirmFastSpawn(sender: lead.id, model: model, cwd: space.path, prompt: prompt)])
        tier = .fast
        try await launch(normal, expected: .standard)
        try await launch(.init(title: "Default", brief: "Third"), expected: .fast)
        try await launch(fast, expected: .fast, requireFast: true)
        #expect(questions.count == 1)

        // The default no longer authorizes the delayed launch when its dependency finishes.
        var delayed = fast
        delayed.after = ["W4"]
        _ = try await desk.perform(.dispatch(work: [delayed]), from: lead.id)
        tier = .standard
        let id = lead.id, settled = Date()
        try await h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { return }
            try state.agents[index].orchestrator?.settle(4, .done, note: "Ready", at: settled)
        }
        desk.pump(id)
        try await eventuallyOnMain("fresh consent refused") {
            h.server.state.agents.first { $0.id == id }?.orchestrator?[5]?.state == .failed
        }
        #expect(questions.count == 2)
        #expect(requests.count == 4)

        tier = .fast
        try await launch(.init(title: "Fast default effort", brief: "No effort pick", kind: .research, speed: .fast),
                         expected: .fast, requireFast: true)
        #expect(questions.count == 2)

        // No sign-in, no binding: refused before any approval even with a Fast default.
        #expect(FileManager.default.createFile(atPath: codex.folder.appendingPathComponent("signed-out").path, contents: nil))
        tier = .fast
        try await refused([fast])
        #expect(questions.count == 2)
    }

    /// Follow-ups respect a person turning Fast on for an explicit-standard worker, surface the real speed-policy refusal
    /// (never false start-retry advice) when an explicit-Fast worker moved off its approved Codex model or onto Kestrel,
    /// and keep the start-failure message for genuine unavailable threads.
    @Test func orchestratorSendAllowsPersonFastUpgradeAndSurfacesPolicyRefusal() async throws {
        try StubPi.installAsEngine()
        let (h, _, _) = try host()
        defer { h.stop() }
        let hosting = ThreadHosting(defaults: {
            .init(model: "codex:openai/gpt-fixture", thinking: .medium, serviceTier: .standard,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        h.server.serveThreads(hosting)
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let now = Date()
        func addThread(_ name: String, engine: AgentEngine, model: String, tier: ServiceTier) async throws -> Agent {
            let pane = LeafPane(cwd: space.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            var agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
            agent.engine = engine
            agent.model = model
            agent.serviceTier = tier
            try await h.server.addAgent(agent, withTab: tab)
            return agent
        }
        // W1: explicit-standard worker that the person later toggled to Fast.
        let standardUpgraded = try await addThread("w1", engine: .codex, model: "openai/gpt-fixture", tier: .fast)
        // W2: explicit-fast Codex worker whose model moved off the approved one.
        let movedModel = try await addThread("w2", engine: .codex, model: "openai/gpt-other", tier: .fast)
        // W3: explicit-fast worker on an unbound Kestrel route.
        let kestrelFast = try await addThread("w3", engine: .kestrel, model: "openai-codex/gpt-fixture", tier: .fast)
        // W4: thread that disappears from server state right before delivery (genuine unavailability).
        let goneAgent = try await addThread("w4", engine: .codex, model: "openai/gpt-fixture", tier: .standard)

        var orchestrator = OrchestratorLead()
        for (title, speed, model, threadID) in [
            ("Standard", ServiceTier.standard, "codex:openai/gpt-fixture", standardUpgraded.id),
            ("Moved", ServiceTier.fast, "codex:openai/gpt-fixture", movedModel.id),
            ("Kestrel", ServiceTier.fast, "kestrel:openai-codex/gpt-fixture", kestrelFast.id),
            ("Gone", ServiceTier.standard, "codex:openai/gpt-fixture", goneAgent.id),
        ] {
            var draft = OrchestratorWork.Draft(title: title, brief: "Do it", kind: .research, spaceID: space.id, model: model, speed: speed)
            draft.model = model
            let number = try orchestrator.add(draft, at: now)
            _ = orchestrator.claim(number, thread: threadID, branch: nil, at: now)
            _ = orchestrator.started(number, thread: threadID, model: model)
            orchestrator.turnEnded(threadID, text: "Done", pullRequest: nil, at: now)
        }
        let leadPane = LeafPane(cwd: space.path)
        let leadTab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(leadPane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: leadTab.id, paneID: leadPane.id, nameIsFinal: true)
        lead.orchestrator = orchestrator
        try await h.server.addAgent(lead, withTab: leadTab)
        h.server.serveOrchestrators(hosting)
        let desk = try #require(h.server.orchestratorDesk)

        // Register live extension connections for W1, W2, W3 so delivery succeeds immediately when policy allows.
        let w1Client = try ExtensionClient(path: h.socketPath)
        try w1Client.send(.helloAgent(agentID: standardUpgraded.id))
        let w2Client = try ExtensionClient(path: h.socketPath)
        try w2Client.send(.helloAgent(agentID: movedModel.id))
        let w3Client = try ExtensionClient(path: h.socketPath)
        try w3Client.send(.helloAgent(agentID: kestrelFast.id))
        // Synchronize registration on the server queue before sending.
        try w1Client.send(.listAgents(id: 1, agentID: standardUpgraded.id))
        _ = try await w1Client.reply()
        try w2Client.send(.listAgents(id: 2, agentID: movedModel.id))
        _ = try await w2Client.reply()
        try w3Client.send(.listAgents(id: 3, agentID: kestrelFast.id))
        _ = try await w3Client.reply()

        // F1: person turning Fast on for an explicit-standard worker must NOT block orchestrator_send.
        let sent = try await desk.perform(.send(work: 1, text: "Please follow up"), from: lead.id)
        #expect(sent == "Sent to W1.")
        guard case .message(_, let delivered, .task) = try await w1Client.reply() else {
            Issue.record("Expected pushed task message to W1"); return
        }
        #expect(delivered.contains("Please follow up"))

        // F2: policy refusal surfaces the speed-policy reason, never "could not be started / Try again in a moment".
        for (workNumber, label) in [(2, "moved model"), (3, "unbound Kestrel")] {
            do {
                _ = try await desk.perform(.send(work: workNumber, text: "No fast carry"), from: lead.id)
                Issue.record("Expected policy refusal for \(label)")
            } catch let refusal as OrchestratorRefusal {
                #expect(refusal.description.contains("approved Codex model"))
                #expect(!refusal.description.contains("could not be started"))
                #expect(!refusal.description.contains("Try again in a moment"))
            }
        }

        // Genuine unavailable thread keeps the original start-failure message.
        let goneID = goneAgent.id
        try await h.server.commitStateOffQueue { state in
            state.agents.removeAll { $0.id == goneID }
        }
        do {
            _ = try await desk.perform(.send(work: 4, text: "Are you there?"), from: lead.id)
            Issue.record("Expected unavailable refusal for W4")
        } catch let refusal as OrchestratorRefusal {
            #expect(refusal.description.contains("could not be started"))
            #expect(refusal.description.contains("Try again in a moment"))
        }
    }

    /// Unrelated lead mutations during the Fast confirmation prompt (another worker finishing, PR link, reminder) do not
    /// invalidate the person's approval or trigger a second prompt; real stop or review-target conflicts still refuse.
    @Test func orchestratorFastApprovalSurvivesUnrelatedLeadMutationDuringPrompt() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let (_, adapter) = try codexSpeedFixture(h)
        h.server.setHarnesses(["codex": true])
        let launched = adapter.appendingPathExtension("env")
        let model = "codex:openai/gpt-fixture"
        let hosting = ThreadHosting(defaults: {
            .init(model: model, thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        h.server.serveThreads(hosting)
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let now = Date()
        let w1Thread = AgentID(), w2Thread = AgentID()
        var orchestrator = OrchestratorLead()
        _ = try orchestrator.add(.init(title: "Unrelated", brief: "Busy", kind: .change, spaceID: space.id), at: now)
        _ = orchestrator.claim(1, thread: w1Thread, branch: "orchestrator/w1-a", at: now)
        _ = orchestrator.started(1, thread: w1Thread, model: model)
        _ = try orchestrator.add(.init(title: "Review target", brief: "Ready", kind: .change, spaceID: space.id), at: now)
        _ = orchestrator.claim(2, thread: w2Thread, branch: "orchestrator/w2-b", at: now)
        _ = orchestrator.started(2, thread: w2Thread, model: model)
        orchestrator.turnEnded(w2Thread, text: "Ready", pullRequest: nil, at: now)

        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.orchestrator = orchestrator
        try await h.server.addAgent(lead, withTab: tab)
        h.server.serveOrchestrators(hosting)
        let desk = try #require(h.server.orchestratorDesk)

        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        var onPrompt: (() async -> Void)?
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            let hook = onPrompt
            onPrompt = nil
            Task { @MainActor in
                await hook?()
                app?.appRelayAnswer(token: token, result: .done(text: "approve_fast"))
            }
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])

        // 1. Unrelated worker W1 finishes + gets a reminder while the Fast confirmation prompt is open for W3.
        let leadID = lead.id
        onPrompt = {
            try? await h.server.commitStateOffQueue { state in
                guard let index = state.agents.firstIndex(where: { $0.id == leadID }) else { return }
                state.agents[index].orchestrator?.turnEnded(w1Thread, text: "W1 finished", pullRequest: nil, at: now)
                _ = state.agents[index].orchestrator?.unattended()
            }
        }
        let fastChange = OrchestratorCall.Dispatch(title: "Fast change", brief: "Person approved", kind: .change, speed: .fast)
        _ = try await desk.perform(.dispatch(work: [fastChange]), from: leadID)
        try await eventuallyOnMain("the Fast worker launches with the single approval") {
            let item = h.server.state.agents.first { $0.id == leadID }?.orchestrator?[3]
            // Fixture harnesses never run a turn, so the claim never confirms: the launch is the process itself.
            return item?.threadID != nil && (try? String(contentsOf: launched, encoding: .utf8))?.contains("SHEPHERD_AGENT_ID=") == true
        }
        let env = try String(contentsOf: launched, encoding: .utf8)
        #expect(env.contains("SHEPHERD_CODEX_SERVICE_TIER=fast\n"))
        #expect(env.contains("SHEPHERD_CODEX_REQUIRE_FAST=1\n"))
        #expect(questions.count == 1)
        try FileManager.default.removeItem(at: launched)

        // 2. Real conflict: review target W2 settles while the Fast review confirmation prompt is open -> refused.
        onPrompt = {
            try? await h.server.commitStateOffQueue { state in
                guard let index = state.agents.firstIndex(where: { $0.id == leadID }) else { return }
                try? state.agents[index].orchestrator?.settle(2, .done, note: "Merged", at: now)
            }
        }
        do {
            _ = try await desk.perform(.dispatch(work: [.init(title: "Fast review", brief: "Review W2", speed: .fast, reviews: 2)]), from: leadID)
            Issue.record("Expected settled review target to refuse dispatch")
        } catch is OrchestratorRefusal {}
        #expect(h.server.state.agents.first { $0.id == leadID }?.orchestrator?.work.count == 3)
        #expect(!FileManager.default.fileExists(atPath: launched.path))

        // 3. Real stop: person stops the lead while the Fast confirmation prompt is open -> refused.
        onPrompt = {
            try? await desk.stop(leadID)
        }
        do {
            _ = try await desk.perform(.dispatch(work: [.init(title: "After stop", brief: "Should not run", kind: .research, speed: .fast)]), from: leadID)
            Issue.record("Expected stop during confirmation to refuse dispatch")
        } catch let refusal as OrchestratorRefusal {
            #expect(refusal.description.contains("stopped"))
        }
        #expect(h.server.state.agents.first { $0.id == leadID }?.orchestrator?.work.count == 3)
        #expect(!FileManager.default.fileExists(atPath: launched.path))
    }

    /// An explicit Fast on a Kestrel route is refused before any approval is sought: the host cannot verify its account
    /// binding, so no listing, approval or default can authorize it. Omitted and standard speeds still ride the user's own
    /// setting, which Kestrel launches keep honoring. Capture the real Kestrel command at the engine boundary.
    /// Never contact a provider.
    @Test func agentSpawnFastExcludesKestrelRoutesFailClosed() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let script = try kestrelSpeedFixture(h)
        h.server.setHarnesses(["kestrel": true])
        var tier = ServiceTier.standard
        h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: "kestrel:openai-codex/gpt-fixture", thinking: .medium, serviceTier: tier,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.serviceTier = .fast
        try await h.server.addAgent(lead, withTab: tab)
        let args = script.appendingPathExtension("args")
        func spawn(_ id: Int, _ speed: ServiceTier?, model: String = "kestrel:", expected: ServiceTier?) async throws {
            let caller = try ExtensionClient(path: h.socketPath)
            try caller.send(.helloAgent(agentID: lead.id))
            let count = h.server.state.agents.count
            try caller.send(.spawnAgent(id: id, agentID: lead.id, cwd: space.path, prompt: "User approved Fast", model: model, speed: speed))
            let reply = try await caller.reply()
            guard let expected else {
                guard case .error(_, "speed_refused", _) = reply else { Issue.record("unexpected \(reply)"); return }
                #expect(h.server.state.agents.count == count)
                #expect(!FileManager.default.fileExists(atPath: args.path))
                return
            }
            guard case .agents(_, let rows, _) = reply else { Issue.record("unexpected \(reply)"); return }
            #expect(h.server.state.agents.first { $0.id == rows.first?.id }?.serviceTier == expected)
            try await eventuallyOnMain("the fixture's launch arguments") {
                (try? String(contentsOf: args, encoding: .utf8))?.contains("gpt-fixture") == true
            }
            let line = try String(contentsOf: args, encoding: .utf8)
            #expect(line.contains("--speed\nfast\n") == (expected == .fast))
            try FileManager.default.removeItem(at: args)
        }
        try await spawn(1, .fast, expected: nil) // No binding the host can verify, however the model is offered.
        try await spawn(2, nil, expected: .standard)
        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            app?.appRelayAnswer(token: token, result: .done(text: "approve_fast"))
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])
        try await spawn(3, .fast, expected: nil) // Even an approval cannot authorize an unbound route.
        try await spawn(4, .fast, model: "kestrel:openai-codex/plain", expected: nil)
        tier = .fast
        try await spawn(5, .standard, expected: .standard)
        try await spawn(6, .fast, expected: nil) // An explicit Fast stays refused when Fast is the default.
        try await spawn(7, nil, expected: .fast) // ...while the default itself still rides through to the launch.
        #expect(questions.isEmpty)
    }

    /// An explicit Fast on a bound Codex route asks once, then rides the authorization to the launch: the harness reads
    /// its listing behind `account/read`, and the launch carries `SHEPHERD_CODEX_REQUIRE_FAST` so a Fast that disappeared
    /// fails instead of silently downgrading. A signed-out Codex refuses before any approval. Never contact a provider.
    @Test func agentSpawnSpeedAuthorizesBoundCodexFast() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let (codex, adapter) = try codexSpeedFixture(h)
        h.server.setHarnesses(["codex": true])
        var tier = ServiceTier.standard
        h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: "codex:openai/gpt-fixture", thinking: .medium, serviceTier: tier,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let space = Space(name: "work", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.serviceTier = .fast
        try await h.server.addAgent(lead, withTab: tab)
        let launched = adapter.appendingPathExtension("env")
        func spawn(_ id: Int, _ speed: ServiceTier?, model: String = "codex:", expected: ServiceTier?,
                   requireFast: Bool = false) async throws {
            let caller = try ExtensionClient(path: h.socketPath)
            try caller.send(.helloAgent(agentID: lead.id))
            let count = h.server.state.agents.count
            try caller.send(.spawnAgent(id: id, agentID: lead.id, cwd: space.path, prompt: "User approved Fast",
                                        model: model, speed: speed))
            let reply = try await caller.reply()
            guard let expected else {
                guard case .error(_, "speed_refused", _) = reply else { Issue.record("unexpected \(reply)"); return }
                #expect(h.server.state.agents.count == count)
                #expect(!FileManager.default.fileExists(atPath: launched.path))
                return
            }
            guard case .agents(_, let rows, _) = reply else { Issue.record("unexpected \(reply)"); return }
            #expect(h.server.state.agents.first { $0.id == rows.first?.id }?.serviceTier == expected)
            try await eventuallyOnMain("the adapter's launch environment") {
                (try? String(contentsOf: launched, encoding: .utf8))?.contains("SHEPHERD_AGENT_ID=") == true
            }
            let env = try String(contentsOf: launched, encoding: .utf8)
            #expect(env.contains("SHEPHERD_CODEX_SERVICE_TIER=\(expected.rawValue)\n"))
            #expect(env.contains("SHEPHERD_CODEX_REQUIRE_FAST=1\n") == requireFast)
            try FileManager.default.removeItem(at: launched)
        }
        try await spawn(1, .fast, expected: nil) // A Fast parent and a user turn are not approval.
        try await spawn(2, nil, expected: .standard)
        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            app?.appRelayAnswer(token: token, result: .done(text: questions.count == 1 ? "approve_fast" : "cancel"))
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])
        try await spawn(3, .fast, expected: .fast, requireFast: true)
        try await spawn(4, .fast, expected: nil)
        #expect(FileManager.default.createFile(atPath: codex.folder.appendingPathComponent("signed-out").path, contents: nil))
        // No sign-in, no binding: refused before any approval, whatever the picker cache still offers.
        try await spawn(5, .fast, model: "codex:openai/gpt-fixture", expected: nil)
        tier = .fast
        // Signed out refuses every launch at admission, so each remaining assertion gets a separate ready fixture.
        _ = try codexSpeedFixture(h)
        try await spawn(6, .standard, model: "codex:openai/gpt-fixture", expected: .standard)
        _ = try codexSpeedFixture(h)
        try await spawn(7, nil, model: "codex:openai/gpt-fixture", expected: .fast)
        let job = AppRelayJob.confirmFastSpawn(sender: lead.id, model: "codex:openai/gpt-fixture",
                                               cwd: space.path, prompt: "User approved Fast")
        #expect(questions == [job, job])
    }

    /// A space's own Codex startup model authorizes an explicit Fast when neither the call nor the global default names
    /// a model: the spawn resolves the model the thread will actually run on before asking. A space without one stays
    /// fail-closed. Never contact a provider.
    @Test func agentSpawnFastUsesTheSpaceStartupModel() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let (codex, adapter) = try codexSpeedFixture(h)
        _ = codex
        h.server.setHarnesses(["codex": true])
        h.server.serveThreads(ThreadHosting(defaults: {
            .init(model: nil, thinking: .medium, serviceTier: .standard,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        let spaceDir = h.dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: spaceDir.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        try Data(#"{"shepherdStartupModel":"codex:openai/gpt-fixture"}"#.utf8)
            .write(to: spaceDir.appendingPathComponent(".shepherd/settings.json"))
        let plainDir = h.dir.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        try await h.server.addSpace(Space(name: "work", path: spaceDir.path))
        try await h.server.addSpace(Space(name: "plain", path: plainDir.path))
        let space = try #require(h.server.state.spaces.first { $0.name == "work" })
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        try await h.server.addAgent(lead, withTab: tab)
        let app = RemoteHostClient(localSocket: path)
        defer { app.disconnect() }
        var questions = [AppRelayJob]()
        app.onAppRelay = { [weak app] token, job in
            questions.append(job)
            app?.appRelayAnswer(token: token, result: .done(text: "approve_fast"))
        }
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd",
                                  capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fastSpawnConfirmationCapability])
        let launched = adapter.appendingPathExtension("env")
        func spawn(_ id: Int, cwd: String, expected: ServiceTier?) async throws {
            let caller = try ExtensionClient(path: h.socketPath)
            try caller.send(.helloAgent(agentID: lead.id))
            let count = h.server.state.agents.count
            try caller.send(.spawnAgent(id: id, agentID: lead.id, cwd: cwd, prompt: "Use the space model", speed: .fast))
            let reply = try await caller.reply()
            guard let expected else {
                guard case .error(_, "speed_refused", _) = reply else { Issue.record("unexpected \(reply)"); return }
                #expect(h.server.state.agents.count == count)
                #expect(!FileManager.default.fileExists(atPath: launched.path))
                return
            }
            guard case .agents(_, let rows, _) = reply, let id = rows.first?.id else { Issue.record("unexpected \(reply)"); return }
            let created = h.server.state.agents.first { $0.id == id }
            #expect(created?.serviceTier == expected)
            #expect(created?.model == "openai/gpt-fixture")
            #expect(created?.runsOnPi == false)
            try await eventuallyOnMain("the adapter's launch environment") {
                (try? String(contentsOf: launched, encoding: .utf8))?.contains("SHEPHERD_AGENT_ID=") == true
            }
            let env = try String(contentsOf: launched, encoding: .utf8)
            #expect(env.contains("SHEPHERD_CODEX_SERVICE_TIER=fast\n"))
            #expect(env.contains("SHEPHERD_CODEX_REQUIRE_FAST=1\n"))
            try FileManager.default.removeItem(at: launched)
        }
        try await spawn(1, cwd: plainDir.path, expected: nil) // No space model and no default: nothing to authorize.
        try await spawn(2, cwd: spaceDir.path, expected: .fast)
        let job = AppRelayJob.confirmFastSpawn(sender: lead.id, model: "codex:openai/gpt-fixture",
                                               cwd: spaceDir.path, prompt: "Use the space model")
        #expect(questions == [job])
    }

    /// agent_spawn may name a harness that is on: its model is checked against the harness's own list, an empty one takes its
    /// first, and one that is off, missing, or doesn't offer the model is refused with what is on. The new thread is told which are on.
    @Test func agentSpawnStartsOnAHarnessThatIsOnAndRefusesOneThatIsOff() async throws {
        let h = try peerHost()
        defer { h.stop() }
        h.server.harnesses = [.kestrel: SpawnHarness()]
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        try await h.server.addAgent(lead, withTab: tab)
        let caller = try ExtensionClient(path: h.socketPath)
        try caller.send(.helloAgent(agentID: lead.id))
        func outcome(_ id: Int, _ reply: ExtensionReply) -> (agent: Agent?, refusal: String?) {
            switch reply {
            case .agents(id, let spawned, _): return (h.server.state.agents.first { $0.id == spawned.first?.id }, nil)
            case .agentResult(id, let result): return (nil, result.text)
            case .error(id, _, let message): return (nil, message)
            case let other: Issue.record("unexpected \(other)"); return (nil, nil)
            }
        }

        // Off: refused, naming what is on.
        try caller.send(.spawnAgent(id: 1, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "kestrel:acme/large"))
        let off = outcome(1, try await caller.reply())
        #expect(off.agent == nil && off.refusal?.contains("Kestrel is off in Settings ▸ Kestrel. Harnesses on: Pi.") == true)

        h.server.setHarnesses(["kestrel": true])
        try caller.send(.spawnAgent(id: 2, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "kestrel:acme/small"))
        let pinned = outcome(2, try await caller.reply())
        #expect(pinned.agent?.engine == .kestrel && pinned.agent?.model == "acme/small")
        try caller.send(.spawnAgent(id: 3, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "kestrel:"))
        let first = outcome(3, try await caller.reply())
        #expect(first.agent?.engine == .kestrel && first.agent?.model == "acme/large", "the harness's first model")
        try caller.send(.spawnAgent(id: 4, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "kestrel:acme/huge"))
        let unknown = outcome(4, try await caller.reply())
        #expect(unknown.agent == nil && unknown.refusal?.contains("Kestrel doesn't offer acme/huge. It offers: acme/large, acme/small.") == true)
        try caller.send(.spawnAgent(id: 5, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "muse:any/model"))
        let missing = outcome(5, try await caller.reply())
        #expect(missing.agent == nil && missing.refusal?.contains("There's no harness called muse. Harnesses on: Pi, Kestrel.") == true)
        try caller.send(.spawnAgent(id: 6, agentID: lead.id, cwd: space.path, prompt: "Check the build", model: "pi:claude-fable-5-1"))
        let pi = outcome(6, try await caller.reply())
        #expect(pi.agent?.runsOnPi == true && pi.agent?.model == "claude-fable-5-1")
        let piID = try #require(pi.agent?.id)
        try await eventuallyOnMain("the spawned pi told which harnesses are on") {
            StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == piID.rawValue && $0.env["SHEPHERD_HARNESSES"] == "pi,kestrel" }
        }
    }

    /// agent_list names the space of every thread, in every space, with its last activity and whether it is asking. Listing a thread in another
    /// space widens nothing: agent_read, agent_send and agent_delete reach a thread by id, in any space, exactly as before (the host checks the
    /// caller's identity and that the target is an ordinary thread, never its space). Pinned so a change to either shows.
    @Test func agentListNamesEverySpaceAndAThreadInAnotherSpaceIsReachedExactlyAsBefore() async throws {
        try StubPi.installAsEngine()
        let (h, _, _) = try host()
        defer { h.stop() }
        h.server.setAgentMessagePolicy(.always)
        let (web, docs) = (Space(name: "acme-web", path: h.dir.path), Space(name: "acme-docs", path: h.dir.appendingPathComponent("docs").path))
        try await h.server.addSpace(web)
        try await h.server.addSpace(docs)
        func thread(_ name: String, in space: Space, lastActiveAt: Double? = nil, waitingOn: String? = nil) async throws -> Agent {
            let pane = LeafPane(cwd: space.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            let agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true, lastActiveAt: lastActiveAt, waitingOn: waitingOn)
            try await h.server.addAgent(agent, withTab: tab)
            return agent
        }
        let lead = try await thread("lead", in: web, lastActiveAt: 2_000)
        let far = try await thread("far", in: docs, lastActiveAt: 1_000, waitingOn: "Which branch?")
        let caller = try ExtensionClient(path: h.socketPath), target = try ExtensionClient(path: h.socketPath)
        try caller.send(.helloAgent(agentID: lead.id))
        try target.send(.helloAgent(agentID: far.id))
        // The target's registration landed once a request addressed to it is answered by the barrier below.
        try target.send(.coordinateAgent(id: 0, agentID: far.id, targetAgentID: far.id, request: .init(operation: .status)))
        guard case .error(0, "self_control", _) = try await target.reply() else { Issue.record("no registration barrier"); return }

        try caller.send(.listAgents(id: 1, agentID: lead.id))
        guard case .agents(1, let peers, _) = try await caller.reply() else { Issue.record("agent_list not served"); return }
        let byName = Dictionary(uniqueKeysWithValues: peers.map { ($0.name, $0) })
        #expect(byName["lead"]?.space == "acme-web" && byName["lead"]?.lastActiveAt == 2_000 && byName["lead"]?.asking == false && byName["lead"]?.isSelf == true)
        #expect(byName["far"]?.space == "acme-docs" && byName["far"]?.lastActiveAt == 1_000 && byName["far"]?.asking == true && byName["far"]?.isSelf == false)

        // The detailed list, over the wire: newest first, and the plain one above stays in the order of the state.
        try caller.send(.listAgents(id: 5, agentID: lead.id, details: true))
        guard case .agents(5, let detailed, let omitted) = try await caller.reply() else { Issue.record("detailed agent_list not served"); return }
        #expect(detailed.map(\.name) == ["lead", "far"] && omitted == 0)

        // agent_read: relayed to the other space's thread.
        try caller.send(.coordinateAgent(id: 2, agentID: lead.id, targetAgentID: far.id, request: .init(operation: .read)))
        guard case .agentRequest(0, let token, far.id, let relayed) = try await target.reply() else { Issue.record("a read of a thread in another space was refused"); return }
        #expect(relayed.operation == .read)
        try target.send(.agentResponse(agentID: far.id, requestID: token, result: .init(text: "no messages")))
        #expect(try await caller.reply() == .agentResult(id: 2, result: .init(text: "no messages")))
        // agent_send: delivered to it.
        try caller.send(.sendToAgent(id: 3, agentID: lead.id, targetAgentID: far.id, text: "ping", delivery: .report))
        guard case .message(_, let delivered, .report) = try await target.reply() else { Issue.record("a message to a thread in another space was not delivered"); return }
        #expect(delivered.contains("ping"))
        #expect(try await caller.reply() == .ok(id: 3))
        // agent_delete: deletes it.
        try caller.send(.coordinateAgent(id: 4, agentID: lead.id, targetAgentID: far.id, request: .init(operation: .delete)))
        guard case .agentResult(4, let deleted) = try await caller.reply(), deleted.code == nil else { Issue.record("agent_delete of a thread in another space was refused"); return }
        #expect(!h.server.state.agents.contains { $0.id == far.id })
    }

    @Test func detailedAgentListReportsCheckoutStatusWithoutFilenamesOrAttribution() async throws {
        let (h, _, _) = try host()
        defer { h.stop() }
        let dirty = try makeScratchRepo(files: ["sub/tracked.txt": "base\n"])
        try git(["branch", "base"], in: dirty)
        try git(["branch", "--set-upstream-to=base"], in: dirty)
        try git(["commit", "--allow-empty", "-qm", "one ahead"], in: dirty)
        let clean = h.dir.appendingPathComponent("linked-checkout")
        try git(["worktree", "add", "-q", "--detach", clean.path], in: dirty)
        let nonGit = try makeScratchDirectory("not-git")
        let unexpected = "private-untracked-name"
        try "not disclosed".write(to: dirty.appendingPathComponent(unexpected), atomically: true, encoding: .utf8)

        func thread(_ name: String, in directory: URL, expected: PeerCheckoutStatus) async throws -> (AgentID, PeerCheckoutStatus) {
            let space = Space(name: name, path: directory.path)
            try await h.server.addSpace(space)
            let pane = LeafPane(cwd: directory.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            let agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
            try await h.server.addAgent(agent, withTab: tab)
            return (agent.id, expected)
        }
        let expected = [try await thread("lead", in: dirty, expected: .dirty),
                        try await thread("shared", in: dirty.appendingPathComponent("sub"), expected: .dirty),
                        try await thread("clean", in: clean, expected: .clean),
                        try await thread("unknown", in: nonGit, expected: .unknown)]
        let caller = try ExtensionClient(path: h.socketPath)
        let agentID = expected[0].0
        try caller.send(.listAgents(id: 1, agentID: agentID))
        guard case .agents(1, let plain, _) = try await caller.reply() else { Issue.record("plain list not served"); return }
        #expect(plain.count == expected.count && plain.allSatisfy { $0.checkoutStatus == nil && $0.commitsAheadOfLocalUpstream == nil })
        try caller.send(.listAgents(id: 2, agentID: agentID, details: true))
        let reply = try await caller.reply()
        guard case .agents(2, let detailed, _) = reply else { Issue.record("detailed list not served"); return }
        #expect(detailed.count == expected.count)
        for (id, checkout) in expected {
            let row = try #require(detailed.first { $0.id == id })
            #expect(row.checkoutStatus == checkout)
            #expect(row.commitsAheadOfLocalUpstream == (checkout == .dirty ? 1 : nil))
        }
        #expect(!String(decoding: try NDJSON.encode(reply), as: UTF8.self).contains(unexpected))
        #expect(h.server.state.agents.count == expected.count)
    }

    @Test func detailedAgentListUsesTheAgentPaneNotTheFirstTerminal() async throws {
        let (h, _, _) = try host()
        defer { h.stop() }
        let clean = try makeScratchRepo(), dirty = try makeScratchRepo()
        for repo in [clean, dirty] {
            try git(["branch", "base"], in: repo)
            try git(["branch", "--set-upstream-to=base"], in: repo)
        }
        try git(["commit", "--allow-empty", "-qm", "agent checkout one ahead"], in: dirty)
        try "pending work\n".write(to: dirty.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let space = Space(name: "acme-web", path: dirty.path)
        try await h.server.addSpace(space)
        let agentID = AgentID()
        let terminal = LeafPane(cwd: clean.path)
        let thread = LeafPane(cwd: dirty.path, agentID: agentID)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .split(
            axis: .horizontal, ratio: 0.5, first: .leaf(terminal), second: .leaf(thread)))
        var agent = Agent(id: agentID, name: "worker", spaceID: space.id, tabID: tab.id, paneID: thread.id, nameIsFinal: true)
        try await h.server.addAgent(agent, withTab: tab)

        func row(id: Int, details: Bool) async throws -> AgentPeerInfo {
            let caller = try ExtensionClient(path: h.socketPath)
            try caller.send(.listAgents(id: id, agentID: agentID, details: details))
            let reply = try await caller.reply()
            let rows: [AgentPeerInfo]
            if case .agents(let replyID, let listed, _) = reply, replyID == id { rows = listed } else { rows = [] }
            return try #require(rows.first { $0.id == agentID })
        }

        let plain = try await row(id: 1, details: false)
        #expect(plain.cwd == clean.path && plain.checkoutStatus == nil && plain.commitsAheadOfLocalUpstream == nil)
        let detailed = try await row(id: 2, details: true)
        #expect(detailed.checkoutStatus == .dirty, "reported \(detailed.checkoutStatus?.rawValue ?? "none"); the first pane is a terminal in a different, clean checkout")
        #expect(detailed.commitsAheadOfLocalUpstream == 1, "the first pane's checkout is zero ahead")
        #expect(detailed.cwd == dirty.path)

        agent.paneID = nil
        try await h.server.updateAgent(agent)
        let missing = try await row(id: 3, details: true)
        #expect(missing.checkoutStatus == .unknown)
        #expect(missing.commitsAheadOfLocalUpstream == nil)
        #expect(missing.cwd.isEmpty)
    }

    /// Two threads that list at the same moment both get the checkouts, from one scan.
    @MainActor
    @Test func overlappingDetailedListsShareOneScan() async throws {
        let (h, _, _) = try host()
        defer { h.stop() }
        let scans = Locked(0)
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let read: @Sendable ([String]) -> [String: PeerCheckouts.Observation] = { directories in
            scans.withValue { $0 += 1 }
            started.signal()
            _ = finish.wait(timeout: .now() + 10)
            return Dictionary(uniqueKeysWithValues: directories.map { ($0, .init(status: .clean)) })
        }
        let server = h.server
        let first = Task { @MainActor in await server.peerCheckouts(["/a"], read: read) }
        try await eventuallyOnMain("the first scan") { started.wait(timeout: .now()) == .success }
        let second = Task { @MainActor in await server.peerCheckouts(["/a"], read: read) }
        // Main actor work runs in order: once this one has run, the second list has joined the scan or begun its own.
        await Task { @MainActor in }.value
        finish.signal(); finish.signal()
        #expect(await first.value == ["/a": .init(status: .clean)])
        #expect(await second.value == ["/a": .init(status: .clean)])
        #expect(scans.withValue { $0 } == 1)
        // The next list looks again.
        finish.signal()
        _ = await server.peerCheckouts(["/a"], read: read)
        #expect(scans.withValue { $0 } == 2)
    }

    /// agent_spawn with place worktree: a new branch from the starter's commit, in the same folder of the repository. A thread three deep
    /// starts none.
    @Test func aThreadStartsAnotherInANewWorktreeAndDepthStopsAChain() async throws {
        try StubPi.installAsEngine()
        // The threads here were started by threads, so no person started their turns: the setting lets them start more.
        let (h, _, _) = try host(threadsStartThreads: true)
        defer { h.stop() }
        let repo = try makeScratchRepo(files: ["README.md": "# acme\n", "web/index.html": "<p>hi</p>\n"])
        let head = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let space = Space(name: "acme-web", path: repo.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(cwd: space.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var lead = Agent(name: "lead", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        lead.startedBy = StartedBy(agentID: AgentID(), agentTitle: "top", at: 1, depth: 2)
        try await h.server.addAgent(lead, withTab: tab)
        let caller = try ExtensionClient(path: h.socketPath)
        try caller.send(.helloAgent(agentID: lead.id))

        let web = repo.appendingPathComponent("web").path
        // A branch belongs to a new worktree: asked for with the checkout as it is, it is refused, not quietly made a worktree.
        try caller.send(.spawnAgent(id: 9, agentID: lead.id, cwd: web, prompt: "x", place: .checkout, branch: "agent/x"))
        guard case .error(9, "invalid", _) = try await caller.reply() else { Issue.record("a branch with place checkout was accepted"); return }
        try caller.send(.spawnAgent(id: 1, agentID: lead.id, cwd: web, prompt: "Shard the UI tests", place: .worktree, branch: "agent/shard-ui"))
        guard case .agents(1, let spawned, _) = try await caller.reply(), let id = spawned.first?.id else { Issue.record("agent_spawn not served"); return }
        let child = try #require(h.server.state.agents.first { $0.id == id })
        #expect(child.worktreeBranch == "agent/shard-ui" && child.worktreeBase == head && child.startedBy?.depth == 3)
        let path = try #require(child.worktreePath)
        try await eventuallyOnMain("its worktree") { FileManager.default.fileExists(atPath: path + "/web/index.html") }
        #expect(spawned.first?.cwd.hasSuffix("/web") == true, "it starts in the same folder of its worktree")

        // The child is three below the thread the person started, and starts one of its own.
        let childCaller = try ExtensionClient(path: h.socketPath)
        try childCaller.send(.helloAgent(agentID: id))
        try childCaller.send(.spawnAgent(id: 2, agentID: id, cwd: space.path, prompt: "Go deeper"))
        guard case .agents(2, let deeper, _) = try await childCaller.reply() else { Issue.record("a thread three deep was refused another"); return }
        #expect(h.server.state.agents.first { $0.id == deeper.first?.id }?.startedBy?.depth == 4)
        // An older build didn't say what the top one may do, so all of them ask first: none starts a freer one.
        #expect(h.server.state.agents.compactMap { $0.startedBy?.asksFirst } == [true, true])
    }

    /// A space whose repository is a clone of a scratch origin, on a host that starts new worktrees fresh. `contacts` counts how often
    /// anything reached the origin: its upload-pack writes a line each time.
    private struct ClonedSpace {
        let h: ScratchServer
        let client: RemoteHostClient
        let origin: URL, clone: URL, log: URL
        let space: Space

        var contacts: Int { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count }
        func commit(_ ref: String, in repo: URL) throws -> String {
            try git(["rev-parse", ref], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        /// A commit someone else pushed to `branch`.
        func push(to branch: String) throws -> String {
            try git(["switch", "-q", branch], in: origin)
            try git(["commit", "-q", "--allow-empty", "-m", "pushed to \(branch)"], in: origin)
            return try commit("HEAD", in: origin)
        }
        func stop() {
            client.disconnect()
            h.stop()
        }
    }

    private func clonedSpace(fetch: Bool = true, projectBase: String? = nil, originHead: String = "main") async throws -> ClonedSpace {
        try StubPi.installAsEngine()
        let (h, path, token) = try host(worktreeBaseMode: .fresh, fetch: fetch)
        let origin = try makeScratchRepo()
        for branch in ["release", "trunk"] { try git(["branch", branch], in: origin) }
        try git(["switch", "-q", originHead], in: origin)
        let clone = h.dir.appendingPathComponent("acme-web"), log = h.dir.appendingPathComponent("contacts")
        try git(["clone", "-q", origin.path, clone.path], in: h.dir)
        let uploadPack = h.dir.appendingPathComponent("upload-pack")
        try "#!/bin/sh\necho contact >> '\(log.path)'\nexec /usr/bin/git upload-pack \"$@\"\n".write(to: uploadPack, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uploadPack.path)
        try git(["config", "remote.origin.uploadpack", "'\(uploadPack.path)'"], in: clone)
        var space = Space(name: "acme-web", path: clone.path)
        space.worktreeBase = projectBase
        try await h.server.addSpace(space)
        return ClonedSpace(h: h, client: try await connect(path, token), origin: origin, clone: clone, log: log, space: space)
    }

    /// Starts a thread in a new worktree as a phone does, and returns the commit its checkout is at.
    private func startedCommit(_ s: ClonedSpace, base: String?, fetchFirst: Bool?) async throws -> String {
        let id = try await s.client.createAgent(spaceID: s.space.id, cwd: s.clone.path, model: nil, thinking: nil, initialPrompt: "Go",
                                                worktreeBranch: "worktree/phone", worktreeBase: base, worktreeFetchFirst: fetchFirst)
        let path = try #require(s.h.server.state.agents.first { $0.id == id }?.worktreePath)
        try await eventuallyOnMain("its worktree") { FileManager.default.fileExists(atPath: path + "/README.md") }
        return try s.commit("HEAD", in: URL(fileURLWithPath: path))
    }

    /// What a phone sends back at Start.
    enum SentBase: Sendable { case asGiven, none, typed(String), typedNewCommit }

    /// The new-thread form reads local refs, and Start's fetch is the only one, whatever base the phone sends back.
    @Test(arguments: [
        (nil, .asGiven, "main", "fetched when the thread starts"),
        ("origin/release", .asGiven, "release", "project default · fetched when the thread starts"),
        (nil, .none, "main", "fetched when the thread starts"),
        ("origin/release", .none, "release", "project default · fetched when the thread starts"),
        (nil, .typed("origin/release"), "release", "fetched when the thread starts"),
        (nil, .typed("origin/HEAD"), "main", "fetched when the thread starts"),
        (nil, .typedNewCommit, "main", "fetched when the thread starts"),
    ] as [(String?, SentBase, String, String)])
    func theFormFetchesNothingAndStartFetchesOnce(projectBase: String?, sent: SentBase, branch: String, note: String) async throws {
        let s = try await clonedSpace(projectBase: projectBase)
        defer { s.stop() }
        let cached = try s.commit("origin/\(branch)", in: s.clone)

        let options = try await s.client.creationOptions(spaceID: s.space.id, cwd: s.clone.path, fetchFirst: nil)
        #expect(options.base == projectBase ?? "origin/main")
        #expect(options.fetchFirst)
        #expect(options.note == note)
        #expect(s.contacts == 0, "a form opened and left fetches nothing")

        let pushed = try s.push(to: branch)
        #expect(pushed != cached)
        _ = try await s.client.creationOptions(spaceID: s.space.id, cwd: s.clone.path, fetchFirst: true)
        #expect(try s.commit("origin/\(branch)", in: s.clone) == cached, "the form leaves the cached ref alone")

        let before = s.contacts
        let base: String? = switch sent {
        case .asGiven: options.base
        case .none: nil
        case .typed(let name): name
        case .typedNewCommit: pushed
        }
        #expect(try await startedCommit(s, base: base, fetchFirst: options.fetchFirst) == pushed)
        #expect(s.contacts - before == 1, "Start fetches once")
    }

    /// Only the remote knows its default branch when origin/HEAD was never recorded: the form still asks, and fetches nothing.
    @Test func theFormAsksTheRemoteForAnUnknownDefaultBranch() async throws {
        let s = try await clonedSpace(originHead: "trunk")
        defer { s.stop() }
        try git(["remote", "set-head", "origin", "--delete"], in: s.clone)
        let cached = try s.commit("origin/trunk", in: s.clone)
        let pushed = try s.push(to: "trunk")

        let options = try await s.client.creationOptions(spaceID: s.space.id, cwd: s.clone.path, fetchFirst: nil)
        #expect(options.base == "origin/trunk", "not the origin/main that is there too")
        #expect(options.note == "fetched when the thread starts")
        #expect(try s.commit("origin/trunk", in: s.clone) == cached)
        #expect(s.contacts == 1, "the lookup alone")
        #expect(try await startedCommit(s, base: options.base, fetchFirst: options.fetchFirst) == pushed)
        #expect(s.contacts == 2)
    }

    /// With fetching off nothing contacts the remote, not even for an unknown default branch, and the notes say what they did.
    @Test(arguments: [(nil, "origin/main", "cached — fetch disabled in settings"),
                      ("origin/release", "origin/release", "project default · cached")] as [(String?, String, String)])
    func withFetchingOffNothingContactsTheRemote(projectBase: String?, base: String, note: String) async throws {
        let s = try await clonedSpace(fetch: false, projectBase: projectBase)
        defer { s.stop() }
        try git(["remote", "set-head", "origin", "--delete"], in: s.clone)
        let cached = try s.commit(base, in: s.clone)
        _ = try s.push(to: String(base.dropFirst("origin/".count)))

        let options = try await s.client.creationOptions(spaceID: s.space.id, cwd: s.clone.path, fetchFirst: nil)
        #expect(options.base == base && options.note == note && !options.fetchFirst)
        #expect(try await startedCommit(s, base: options.base, fetchFirst: options.fetchFirst) == cached)
        #expect(s.contacts == 0)
    }

    /// Start's fetch failing leaves the cached base, as it did.
    @Test func aThreadStartsFromTheCachedBaseWhenItsFetchFails() async throws {
        let s = try await clonedSpace()
        defer { s.stop() }
        let options = try await s.client.creationOptions(spaceID: s.space.id, cwd: s.clone.path, fetchFirst: nil)
        let cached = try s.commit("origin/main", in: s.clone)
        try git(["remote", "set-url", "origin", s.h.dir.appendingPathComponent("gone").path], in: s.clone)
        #expect(try await startedCommit(s, base: options.base, fetchFirst: options.fetchFirst) == cached)
    }

    /// With Threads can start threads off, a thread whose turn a person didn't start is refused; one whose turn a person started may start
    /// threads, as many as it likes.
    @Test func agentSpawnNeedsAPersonsTurnAndHasNoLimit() async throws {
        try StubPi.installAsEngine()
        let (h, _, _) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        func thread(_ name: String, startedBy: StartedBy? = nil, order: Int) async throws -> Agent {
            let pane = LeafPane(cwd: space.path)
            let tab = ShepherdCore.Tab(spaceID: space.id, order: order, layout: .leaf(pane))
            var agent = Agent(name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
            agent.startedBy = startedBy
            try await h.server.addAgent(agent, withTab: tab)
            return agent
        }
        let lead = try await thread("lead", order: 0)
        let sent = try await thread("sent", startedBy: StartedBy(agentID: lead.id, agentTitle: "lead", at: 1, depth: 1), order: 1)
        let sentCaller = try ExtensionClient(path: h.socketPath)
        try sentCaller.send(.helloAgent(agentID: sent.id))
        try sentCaller.send(.spawnAgent(id: 1, agentID: sent.id, cwd: space.path, prompt: "Go on"))
        guard case .error(1, "not_asked", _) = try await sentCaller.reply() else { Issue.record("a thread no person prompted started one"); return }

        let caller = try ExtensionClient(path: h.socketPath)
        try caller.send(.helloAgent(agentID: lead.id))
        for id in 2...13 {
            try caller.send(.spawnAgent(id: id, agentID: lead.id, cwd: space.path, prompt: "Part \(id)"))
            guard case .agents(id, _, _) = try await caller.reply() else { Issue.record("spawn \(id) refused"); return }
        }
        #expect(h.server.state.agents.count { $0.startedBy?.agentID == lead.id } == 13, "the twelve and the idle one")
    }

    @Test func locatingASpaceAtTheFolderItHasStopsNoThread() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: PiSessionFolder.realPath(h.dir.path))
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        let id = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil)
        let session = try #require(h.server.state.tabs.first?.layout.firstLeaf.sessionID)

        try await h.server.relocateSpaceStoppingThreads(space.id, to: space.path)

        #expect(await h.server.sessionInfo(sessionID: session)?.isAlive == true)
        #expect(h.server.state.agents.map(\.id) == [id])
    }

    @Test func theAppMovesADormantThreadToAnotherSpaceAndItStaysDormant() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let source = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(source)
        let folder = h.dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = Space(name: "acme-docs", path: folder.path, parentID: source.id, parentIsExplicit: true)
        try await h.server.addSpace(destination)
        let pane = LeafPane(cwd: source.path)
        let tab = ShepherdCore.Tab(spaceID: source.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "Docs pass", spaceID: source.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        try await h.server.addAgent(agent, withTab: tab)
        let sessions = h.server.pi.sessionsRoot.appendingPathComponent(PiSessionFolder.name(forCwd: source.path))
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let header: [String: Any] = ["type": "session", "id": agent.effectivePiSessionID, "version": 3, "cwd": source.path]
        try (JSONSerialization.data(withJSONObject: header) + Data("\n".utf8))
            .write(to: sessions.appendingPathComponent("test_\(agent.effectivePiSessionID).jsonl"))
        let client = try await connect(path, token)
        defer { client.disconnect() }

        try await client.agentAction(agentID: agent.id, action: .move(spaceID: destination.id))

        #expect(h.server.state.agents.first { $0.id == agent.id }?.spaceID == destination.id)
        #expect(h.server.state.tabs.first { $0.id == tab.id }?.spaceID == destination.id)
        #expect(!StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == agent.id.rawValue }, "a dormant thread stays dormant")
    }

    /// The branch card's "move here" on This Mac: the host re-points a live thread at the worktree
    /// that has the branch, its pi starting again there, then back to the main checkout as an
    /// ordinary thread. No git runs, and the worktree it left stays.
    @Test func theAppMovesAThreadToTheCheckoutThatHasABranchAndItsPiRestartsThere() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let repo = try makeScratchRepo()
        let worktree = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-payout")
        defer { for url in [repo, worktree] { try? FileManager.default.removeItem(at: url) } }
        try git(["worktree", "add", "-q", "-b", "agent/payout-ui", worktree.path], in: repo)
        let (main, linked) = (PiSessionFolder.realPath(repo.path), PiSessionFolder.realPath(worktree.path))
        let space = Space(name: "acme-web", path: main)
        try await h.server.addSpace(space)
        let agentID = AgentID()
        let pane = LeafPane(cwd: main, agentID: agentID)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(id: agentID, name: "Payout screen", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true,
                          piSessionID: "stub-session")
        try await h.server.addAgent(agent, withTab: tab)
        PiSessionFile.seedIfMissing(sessionID: "stub-session", cwd: main, sessionsRoot: h.server.pi.sessionsRoot)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.worktreeMoveCapability))

        func serving(in cwd: String) async throws {
            try await eventually("pi to serve in \(cwd)") { @Sendable in
                guard let session = h.server.state.tabs.first?.layout.firstLeaf.sessionID,
                      let info = await h.server.sessionInfo(sessionID: session), info.isAlive, info.cwd == cwd else { return false }
                return await h.server.threadServes(sessionID: session)
            }
        }
        // Started as opening the thread would.
        _ = try await h.server.respawnAgent(AgentSpawn(agent: agent, cwd: "", settings: AgentLaunchSettings()))
        try await serving(in: main)

        var busy = try #require(h.server.state.agents.first)
        busy.status = .working
        try await h.server.updateAgent(busy)
        await #expect(throws: RemoteHostClientError.self, "a running thread stays") {
            _ = try await client.agentQuery(agentID: agent.id, query: .moveToCheckout(path: linked, branch: "agent/payout-ui"))
        }
        busy.status = .idle
        try await h.server.updateAgent(busy)
        await #expect(throws: RemoteHostClientError.self, "a checkout on another branch is refused") {
            _ = try await client.agentQuery(agentID: agent.id, query: .moveToCheckout(path: linked, branch: "main"))
        }
        #expect(h.server.state.tabs.first?.layout.firstLeaf.cwd == main)

        #expect(try await client.agentQuery(agentID: agent.id, query: .moveToCheckout(path: linked, branch: "agent/payout-ui")) == .ok)
        let moved = try #require(h.server.state.agents.first)
        #expect(moved.worktreeBranch == "agent/payout-ui" && moved.worktreePath == linked)
        #expect(h.server.state.tabs.first?.layout.firstLeaf.cwd == linked)
        try await serving(in: linked)
        #expect(PiSessionFile.exists(sessionID: "stub-session", cwd: linked, sessionsRoot: h.server.pi.sessionsRoot))

        #expect(try await client.agentQuery(agentID: agent.id, query: .moveToCheckout(path: main, branch: "main")) == .ok)
        let back = try #require(h.server.state.agents.first)
        #expect(back.worktreeBranch == nil && back.worktreePath == nil)
        try await serving(in: main)
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("README.md").path), "the worktree it left stays")
        #expect(try git(["branch", "--show-current"], in: worktree).trimmingCharacters(in: .whitespacesAndNewlines) == "agent/payout-ui")
    }

    @Test func aThreadWithNoProjectWhoseFolderIsGoneMovesToTheFolderChosen() async throws {
        let (h, path, token) = try host()
        defer { h.stop() }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("shp-located-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (old, chosen) = (scratch.appendingPathComponent("gone", isDirectory: true), scratch.appendingPathComponent("chosen", isDirectory: true))
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let space = Space(name: "No space", path: scratch.path, hidden: true, holdsThreads: true)
        try await h.server.addSpace(space)
        let agentID = AgentID()
        let cwd = PiSessionFolder.realPath(old.path)
        let pane = LeafPane(cwd: cwd, agentID: agentID)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        try await h.server.addAgent(Agent(id: agentID, name: "Loose thread", spaceID: space.id, tabID: tab.id, paneID: pane.id,
                                          nameIsFinal: true), withTab: tab)
        let client = try await connect(path, token)
        defer { client.disconnect() }

        await #expect(throws: RemoteHostClientError.self, "a thread whose folder is there stays") {
            _ = try await client.agentQuery(agentID: agentID, query: .moveToCheckout(path: chosen.path, branch: ""))
        }
        try FileManager.default.removeItem(at: old)
        #expect(try await client.agentQuery(agentID: agentID, query: .moveToCheckout(path: chosen.path, branch: "")) == .ok)
        #expect(h.server.state.tabs.first?.layout.firstLeaf.cwd == PiSessionFolder.realPath(chosen.path))
    }

    @Test func theAppMakesADesignAndItsAgentStartsInTheDesignsFolder() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        h.server.setDesignsServed(true)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        try await eventuallyOnMain("the host to serve designs") { client.capabilities.contains(RemoteProtocol.designsCapability) }

        guard case .created(let designID, let agentID?) = try await client.design(.create(RemoteDesignCreate(brief: "A pricing page for acme-web"))) else {
            Issue.record("expected a design with its agent"); return
        }
        let agent = try #require(h.server.state.agents.first { $0.id == agentID })
        #expect(agent.designID == designID && h.server.state.designs.first { $0.id == designID }?.agentID == agentID)
        let folder = try #require(h.server.designs.folder(for: designID))
        #expect(h.server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.cwd == folder.path)
        try await eventuallyOnMain("the stub pi to launch") { StubPi.launches().contains { $0.env["SHEPHERD_AGENT_ID"] == agentID.rawValue } }
        // Open on it answers the running agent rather than starting another.
        #expect(try await client.design(.ensureAgent(designID: designID)) == .agent(agentID))
    }

    @Test func openingADormantThreadStartsItsPi() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        let agentID = AgentID()
        let threadPane = LeafPane(cwd: h.dir.path, agentID: agentID)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(threadPane))
        let agent = Agent(id: agentID, name: "worker", spaceID: space.id, tabID: tab.id, paneID: threadPane.id)
        try await h.server.putState(ShepherdState(spaces: [space], tabs: [tab], agents: [agent]))
        let client = try await connect(path, token)
        defer { client.disconnect() }

        await #expect(throws: RemoteHostClientError.self) { _ = try await client.nativeThread(agentID: agent.id, request: .snapshot()) }
        try await eventuallyOnMain("its pi to start and bind", timeout: .seconds(20)) {
            h.server.state.tabs.first?.layout.leaf(withID: threadPane.id)?.sessionID != nil
        }
    }

    /// A hosted thread (no app consumer: Shepherd Nightly's background host) whose pi is killed
    /// from outside keeps its agent and says it stopped. It reads idle, so a draining host is not
    /// held for it, and opening it again never starts another pi: only Retry does.
    @Test func aHostedThreadWhosePiStopsOnItsOwnWaitsAndNeverRestarts() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        func dormant(_ name: String) -> (Agent, Tab) {
            let agentID = AgentID()
            let pane = LeafPane(cwd: h.dir.path, agentID: agentID)
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            return (Agent(id: agentID, name: name, spaceID: space.id, tabID: tab.id, paneID: pane.id), tab)
        }
        let (stopped, stoppedTab) = dormant("worker"), (control, controlTab) = dormant("control")
        try await h.server.putState(ShepherdState(spaces: [space], tabs: [stoppedTab, controlTab], agents: [stopped, control]))
        let client = try await connect(path, token)
        defer { client.disconnect() }
        func launches(_ agent: Agent) -> Int { StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == agent.id.rawValue }.count }
        @Sendable func snapshot(_ agent: Agent) async throws -> NativeThreadSnapshot? { try await client.nativeThread(agentID: agent.id, request: .snapshot()).snapshotValue }

        // Opening a dormant thread starts its pi.
        _ = try? await snapshot(stopped)
        try await eventually("its pi to serve", timeout: .seconds(20)) { @Sendable in (try? await snapshot(stopped))?.piSessionID.isEmpty == false }
        // Polls that arrive while the first pi starts can each ask for one; once it serves, none do.
        let started = launches(stopped)
        #expect(started >= 1)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: stopped.id, status: .working))
        try await eventuallyOnMain("the thread to read working") { h.server.state.agents.first { $0.id == stopped.id }?.status == .working }
        #expect(!h.server.quietForDrain)

        let pid = try await h.server.enqueue { @Sendable in try #require(h.server.rpcThread(forAgent: stopped.id)).session.processIdentifier }
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the client to read that it stopped") { @Sendable in
            (try? await snapshot(stopped))?.startProblem == NativeStartProblem(kind: .stopped, signal: 9)
        }
        try await eventuallyOnMain("the thread to read idle") { h.server.state.agents.first { $0.id == stopped.id }?.status == .idle }
        #expect(h.server.quietForDrain, "a stopped thread does not hold the host's drain")

        for _ in 0..<3 { #expect(try await snapshot(stopped)?.startProblem?.kind == .stopped) }
        // A thread opened after them starts: whatever demand the stopped one raised has been served by now.
        _ = try? await snapshot(control)
        try await eventuallyOnMain("the other thread's pi to launch") { launches(control) == 1 }
        #expect(launches(stopped) == started, "no pi starts for a thread that stopped on its own")

        // Retry (`restartPi`) starts it again.
        try await client.agentAction(agentID: stopped.id, action: .restartPi(newConversation: false))
        try await eventually("its pi to serve again", timeout: .seconds(20)) { @Sendable in
            let thread = try? await snapshot(stopped)
            return thread?.startProblem == nil && thread?.piSessionID.isEmpty == false
        }
        #expect(launches(stopped) == started + 1)
    }

    @Test func theAppOpensStartsRenamesReadsAndClosesATerminal() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        let id = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil)
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        func leaf(_ paneID: PaneID) -> LeafPane? { h.server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: paneID) }

        // A new tab's shell starts with it.
        let opened = try await client.openPane(agentID: id, relativeTo: agent.paneID!, axis: .vertical)
        let session = try #require(leaf(opened)?.sessionID)
        #expect(await h.server.sessionInfo(sessionID: session)?.isAlive == true)
        client.write(sessionID: session, data: Data("echo HOSTED_SHELL\n".utf8))
        try await h.waitForScreen(session, toContain: "HOSTED_SHELL")

        try await client.agentAction(agentID: id, action: .renameTerminal(paneID: opened, title: "server"))
        #expect(leaf(opened)?.title == "server")

        // A terminal restored with no shell starts on demand, once.
        h.server.killSession(session)
        try await h.server.updatePaneSession(tabID: agent.tabID, paneID: opened, sessionID: nil)
        try await client.agentAction(agentID: id, action: .startTerminal(paneID: opened))
        let restarted = try #require(leaf(opened)?.sessionID)
        #expect(restarted != session)
        try await client.agentAction(agentID: id, action: .startTerminal(paneID: opened))
        #expect(leaf(opened)?.sessionID == restarted, "a running shell is kept")

        // Two demands while it starts (a view shown again, a phone) share the one start, neither fails.
        h.server.killSession(restarted)
        try await h.server.updatePaneSession(tabID: agent.tabID, paneID: opened, sessionID: nil)
        async let first: Void = client.agentAction(agentID: id, action: .startTerminal(paneID: opened))
        async let second: Void = client.agentAction(agentID: id, action: .startTerminal(paneID: opened))
        _ = try await (first, second)
        let shared = try #require(leaf(opened)?.sessionID)
        #expect(shared != restarted)
        #expect(await h.server.sessionInfo(sessionID: shared)?.isAlive == true)

        // The thread itself is never a terminal.
        await #expect(throws: RemoteHostClientError.self) {
            try await client.agentAction(agentID: id, action: .startTerminal(paneID: agent.paneID!))
        }
        // An agent's own terminal tools.
        let listed = await h.server.handleTerminalRequest(.list(agentID: id), hosting: ThreadHosting(
            defaults: { fatalError() }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        #expect(listed == .panes([PaneInfo(id: opened, cwd: h.dir.path, isAgentPane: false, isFocused: false, isAlive: true)]))

        try await client.closePane(agentID: id, paneID: opened)
        #expect(leaf(opened) == nil)
    }

    /// A terminal whose folder is gone is refused: a command meant for it never runs in the home folder.
    @Test func aTerminalInAMissingFolderIsRefusedAndNothingIsTyped() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        defer { client.disconnect() }
        let id = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil)
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        func layout() -> PaneNode? { h.server.state.tabs.first { $0.id == agent.tabID }?.layout }
        let hosting = ThreadHosting(defaults: { fatalError() }, launch: { AgentLaunchSettings() },
                                    shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        let before = try #require(layout())
        let sessions = await h.server.listSessions().count
        let gone = h.dir.path + "/gone"

        let outcome = await h.server.handleTerminalRequest(
            .open(agentID: id, axis: .vertical, cwd: gone, relativeTo: nil, command: "rm build.log"), hosting: hosting)

        #expect(outcome == .failed(code: "no_such_directory", message: "\(gone) is missing"))
        #expect(layout() == before)
        #expect(await h.server.listSessions().count == sessions)

        // A restored tab whose folder has gone starts no shell either.
        let opened = try await client.openPane(agentID: id, relativeTo: agent.paneID!, axis: .vertical)
        let session = try #require(layout()?.leaf(withID: opened)?.sessionID)
        h.server.killSession(session)
        try await h.server.updatePaneSession(tabID: agent.tabID, paneID: opened, sessionID: nil)
        let moved = try #require(layout()).updatingLeaf(opened) { $0.cwd = gone }
        try await h.server.updateLayoutStructure(tabID: agent.tabID, layout: moved)
        await #expect(throws: RemoteHostClientError.self) {
            try await client.agentAction(agentID: id, action: .startTerminal(paneID: opened))
        }
        #expect(layout()?.leaf(withID: opened)?.sessionID == nil)
    }

    /// The app tells the host which pane has its keyboard (`focusThread`) and its terminals report
    /// their grid: `terminal_list` marks the focused one, and a terminal no view measured starts at
    /// the last grid this Mac's app reported, not 80×24. The focus goes with the app.
    @Test func theAppsFocusedTerminalAndLastGridReachTheHost() async throws {
        try StubPi.installAsEngine()
        let (h, path, token) = try host()
        defer { h.stop() }
        let space = Space(name: "acme-web", path: h.dir.path)
        try await h.server.addSpace(space)
        let client = try await connect(path, token)
        let id = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil, initialPrompt: nil)
        let agent = try #require(h.server.state.agents.first { $0.id == id })
        let hosting = ThreadHosting(defaults: { fatalError() }, launch: { AgentLaunchSettings() },
                                    shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        func focused() async -> [PaneID] {
            guard case .panes(let panes) = await h.server.handleTerminalRequest(.list(agentID: id), hosting: hosting) else { return [] }
            return panes.filter(\.isFocused).map(\.id)
        }

        let measured = try await client.openPane(agentID: id, relativeTo: agent.paneID!, axis: .vertical)
        let session = try #require(h.server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: measured)?.sessionID)
        _ = try await client.attach(sessionID: session, cols: 132, rows: 41)
        try await client.focusThread(id, pane: measured)
        #expect(await focused() == [measured])

        guard case .opened(let unseen) = await h.server.handleTerminalRequest(
            .open(agentID: id, axis: .vertical, cwd: nil, relativeTo: nil, command: "stty size"), hosting: hosting) else {
            Issue.record("no terminal opened")
            return
        }
        let unseenSession = try #require(h.server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: unseen.id)?.sessionID)
        try await h.waitForScreen(unseenSession, toContain: "41 132")

        client.disconnect()
        let server = h.server
        try await eventually("the app's focus to go with it") { @Sendable in
            await server.enqueueValue { @Sendable in server.localFocusedPane } == nil
        }
        #expect(await focused().isEmpty)
    }

    @Test func pendingStartupReceiptsSurviveManyUnrelatedLaunches() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Space(name: "Shop", path: h.dir.path)
        try await h.server.addSpace(space)
        var ids: [AgentID] = []
        for _ in 0..<70 {
            let id = AgentID()
            let pane = LeafPane(cwd: h.dir.path, agentID: id)
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            try await h.server.addAgent(Agent(id: id, name: "w", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
            ids.append(id)
            h.server.stashStartupReceipt(AgentStartupReceipt(agentID: id, sessionID: SessionID(), openingID: nil,
                                                             updates: AsyncStream { _ in }, isRetry: false))
        }
        let first = try #require(h.server.takeStartupReceipt(for: ids[0]), "the first launch's receipt survives 69 unrelated launches")
        #expect(first.agentID == ids[0])
    }
}

/// A harness that lists two models and starts nothing, for agent_spawn's choice of harness.
private struct SpawnHarness: AgentHarness {
    var id: AgentEngine { .kestrel }
    var name: String { "Kestrel" }
    var note: String { "0.0.0" }
    func runs(_ config: NewAgentConfig) -> Bool { true }
    var listing = ModelListing(models: ["acme/large", "acme/small"], defaultModel: "acme/large")
    func models() -> ModelListing { listing }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand { SessionCommand(argv: ["/bin/sleep", "30"], env: [:]) }
}
