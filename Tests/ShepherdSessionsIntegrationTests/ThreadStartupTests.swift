import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A thread's availability while its pi starts: an agent whose pi is not serving yet is
/// `native_starting` (never an error), and one whose pi is gone is `native_unavailable` with
/// the reason. The stub's startup gate holds pi before it reads stdin, as a slow pi does.
@Suite("Native thread startup", .integrationTimeLimit)
struct ThreadStartupTests {
    private static let gate = "release-pi"

    private func code(_ body: () async throws -> NativeThreadResult) async -> String? {
        do { return try await body().failureCode } catch let error as RemoteHostClientError {
            if case .rejected(let code, _) = error { return code }
            return String(describing: error)
        } catch { return String(describing: error) }
    }

    /// The app adds an agent before it spawns and binds its pi, and a restored agent keeps
    /// the previous run's session in its pane until its pi respawns.
    @Test(arguments: [nil, SessionID()])
    func anAgentWhosePaneHasNoLivePiYetIsStarting(_ binding: SessionID?) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space()
        let worker = Fixture.agent(in: space, sessionID: binding)
        try await h.seed(Fixture.workspace([worker], space: space))

        let error = await #expect(throws: RemoteHostClientError.self) {
            _ = try await h.server.nativeThread(agentID: worker.agent.id, request: .snapshot())
        }
        guard case .rejected(NativeThreadCode.starting, _)? = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test func aPiThatHasNotAnsweredYetIsStartingUntilItServes() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": Self.gate])

        #expect(try await pi.request(.snapshot()) == .failure(code: NativeThreadCode.starting, message: "The agent is starting."))
        #expect(try await pi.request(.snapshot()).failureCode == NativeThreadCode.starting, "still starting, not failed")

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        let ready = try await pi.ready()
        #expect(ready.piSessionID == "stub-session")
    }

    /// A new agent's opening prompt waits on the host while pi starts and goes the moment pi
    /// serves: the first snapshot any client gets already shows it, as the row `OpeningPrompt`
    /// previews, and it lands as one user message, never two.
    @Test(arguments: ["tools:0 Fix the build", "tools:0 " + String(repeating: "long prompt é中🐑\n", count: 2000)])
    func theOpeningPromptIsInTheFirstSnapshotAndLandsOnce(text: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let opening = try #require(OpeningPrompt(text, agentID: pi.agent.id))
        await h.server.sendOpeningPrompt(opening, sessionID: pi.sessionID)
        #expect(try await pi.request(.snapshot()).failureCode == NativeThreadCode.starting)

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        var first: NativeThreadSnapshot?
        try await eventually("pi to serve its thread") {
            first = try await pi.request(.snapshot()).snapshotValue
            return first != nil
        }
        let shown = try #require(first).messages + (first?.provisional ?? [])
        let row = try #require(shown.first { $0.role == "user" && $0.operationID == opening.operationID }, "the first snapshot shows the prompt")
        #expect(row.blocks.map(\.text) == [opening.text])
        if row.status == "pending" { #expect(row.entryID == opening.pendingRow(at: 0).entryID) }

        let settled = try await pi.snapshot("the opening turn to settle") { s in
            !s.running && s.provisional.isEmpty && s.messages.contains { $0.role == "assistant" && $0.blocks.contains { $0.text == "Reply to \(opening.text)" } }
        }
        let landed = settled.messages.filter { $0.role == "user" && $0.blocks.map(\.text) == [opening.text] }
        #expect(landed.count == 1)
        #expect(landed.first?.operationID == opening.operationID, "the row keeps its identity as pi's message")
        #expect(pi.stdin("prompt").count == 1)
    }

    /// A person's send while pi starts is answered at once: the host holds it and hands it to pi the moment the thread
    /// serves, after the opening prompt. Asked again with the same operation (a client retrying), it is the same answer, and
    /// each message lands once, in the order sent.
    @Test func aSendWhilePiStartsIsHeldAndLandsOnceAfterTheOpeningPrompt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let opening = try #require(OpeningPrompt("tools:0 Fix the build", agentID: pi.agent.id))
        await h.server.sendOpeningPrompt(opening, sessionID: pi.sessionID)
        let operation = UUID()
        let send = NativeThreadRequest.send(expectedSessionID: "", generation: "preview", operationID: operation,
                                            text: "tools:0 Then the tests", delivery: .followUp)
        #expect(try await pi.request(send) == .accepted(operationID: operation), "held while pi starts")
        #expect(try await pi.request(send) == .accepted(operationID: operation), "the same operation, the same answer")
        #expect(try await pi.request(.snapshot()).failureCode == NativeThreadCode.starting, "pi still starting")
        #expect(pi.stdin("prompt").isEmpty)

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        let settled = try await pi.snapshot("both turns to settle") { s in
            !s.running && s.provisional.isEmpty && (s.queue?.items.isEmpty ?? true)
                && s.messages.filter { $0.role == "assistant" && $0.blocks.contains { $0.text.hasPrefix("Reply to") } }.count == 2
        }
        let users = settled.messages.filter { $0.role == "user" && $0.operationID != nil }
        #expect(users.map(\.operationID) == [opening.operationID, operation])
        #expect(users.map { $0.blocks.map(\.text) } == [[opening.text], ["tools:0 Then the tests"]])
        #expect(pi.stdin("prompt").count == 2, "each message went to pi once")
    }

    /// Whatever a send carries is held with it while pi starts: its images, and the page elements whose fence pi reads ahead of
    /// its words. It reaches pi as a send to a serving thread would.
    @Test func aSendWithImagesAndPageElementsWhilePiStartsIsHeldWithEverything() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let png = NativeImage(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        let element = BrowserElement(page: "http://localhost:5173/checkout", selector: "button.pay", label: "Pay", width: 240, height: 44,
                                     html: "<button>Pay</button>")
        let operation = UUID()
        let send = NativeThreadRequest.send(expectedSessionID: "", generation: "", operationID: operation, text: "tools:0 Fix this button",
                                            delivery: .followUp, images: [png], browserElements: [element])
        #expect(try await pi.request(send) == .accepted(operationID: operation), "held while pi starts")

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        let prompt = try await pi.waitForStdin("prompt")
        let message = try #require(prompt["message"] as? String)
        #expect(message.contains("button.pay") && message.hasSuffix("tools:0 Fix this button"), "the element's fence, then the words: \(message)")
        #expect((prompt["images"] as? [[String: Any]])?.map { $0["data"] as? String } == [png.data.base64EncodedString()])
        let settled = try await pi.snapshot("its turn to settle") { s in !s.running && s.provisional.isEmpty && s.messages.contains { $0.operationID == operation } }
        #expect(settled.messages.filter { $0.operationID == operation }.count == 1)
        #expect(pi.stdin("prompt").count == 1)
    }

    /// A message sent to a thread whose pi has not been spawned yet (a saved thread just opened) is taken at once and goes to
    /// the pi bound to the thread next, once.
    @Test func aSendBeforeTheThreadsPiExistsGoesToItOnceItIsBound() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(path: h.dir.path)
        let saved = Fixture.agent(in: space)
        try await h.seed(Fixture.workspace([saved], space: space))
        let operation = UUID()
        let send = NativeThreadRequest.send(expectedSessionID: saved.agent.effectivePiSessionID, generation: "preview", operationID: operation,
                                            text: "tools:0 Picking this back up", delivery: .followUp)
        #expect(try await h.server.nativeThread(agentID: saved.agent.id, request: send) == .accepted(operationID: operation))
        #expect(try await h.server.nativeThread(agentID: saved.agent.id, request: send) == .accepted(operationID: operation), "asked again")

        let log = h.dir.appendingPathComponent("stdin-saved.log")
        let session = try await h.server.createSession(params: CreateSessionParams(
            cwd: space.path, command: StubPi.command, env: ["STUB_PI_LOG": log.path], runtime: .rpc))
        try await h.server.updatePaneSession(tabID: saved.tab.id, paneID: try #require(saved.agent.paneID), sessionID: session.id)
        let pi = PiAgent(host: h, agent: saved.agent, sessionID: session.id, log: log)
        let settled = try await pi.snapshot("the message's turn to settle") { s in
            !s.running && s.provisional.isEmpty && s.messages.contains { $0.operationID == operation }
        }
        #expect(settled.messages.filter { $0.operationID == operation }.count == 1)
        #expect(pi.stdin("prompt").count == 1, "it went to pi once")
    }

    /// Images attached to a new thread go to pi with its opening prompt, in the same prompt, and
    /// the pending row counts them.
    @Test func theOpeningPromptsImagesGoToPiWithIt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let png = NativeImage(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        let jpeg = NativeImage(mimeType: "image/jpeg", data: Data([0xFF, 0xD8]))
        let opening = try #require(OpeningPrompt("tools:0 Match this", images: [png, jpeg], agentID: pi.agent.id))
        await h.server.sendOpeningPrompt(opening, sessionID: pi.sessionID)

        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        let prompt = try await pi.waitForStdin("prompt")
        #expect(prompt["message"] as? String == opening.text)
        let images = try #require(prompt["images"] as? [[String: Any]])
        #expect(images.map { $0["mimeType"] as? String } == ["image/png", "image/jpeg"])
        #expect(images.first?["data"] as? String == png.data.base64EncodedString())
        let settled = try await pi.snapshot("the opening turn to settle") { s in
            !s.running && s.provisional.isEmpty && s.messages.contains { $0.role == "assistant" }
        }
        let landed = try #require(settled.messages.first { $0.role == "user" && $0.operationID == opening.operationID })
        #expect(landed.blocks.filter { $0.kind == .unsupportedImage }.count == 2)
    }

    /// The server tells the app the moment an agent's pi serves its thread, once, whether the
    /// agent's pane was bound to that pi before it served or only after.
    @Test(arguments: [true, false])
    func theServerAnnouncesOnceWhenAnAgentsPiServes(boundBeforeServing: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let announced = Locked<[AgentID]>([])
        h.server.onNativeThreadServable = { id in announced.withValue { $0.append(id) } }
        let session = try await h.server.createSession(params: CreateSessionParams(
            cwd: h.dir.path, command: StubPi.command, env: ["STUB_PI_STARTUP_GATE": Self.gate], runtime: .rpc))
        let space = Space(name: "rpc", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(sessionID: session.id, cwd: h.dir.path)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "rpc", spaceID: space.id, tabID: tab.id, paneID: pane.id)

        if boundBeforeServing { try await h.server.addAgent(agent, withTab: tab) }
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent(Self.gate).path, contents: nil)
        if !boundBeforeServing {
            try await eventually("the unbound pi to serve") { await h.server.threadServes(sessionID: session.id) }
            await drainMainQueue()
            #expect(announced.current.isEmpty, "nothing to announce until an agent is bound to it")
            try await h.server.addAgent(agent, withTab: tab)
        }

        try await eventually("the server to announce the agent's thread") { announced.current == [agent.id] }
        #expect(try await h.server.nativeThread(agentID: agent.id, request: .snapshot()).snapshotValue?.piSessionID == "stub-session")
        try await h.server.renameAgent(agent.id, to: "renamed")
        await drainMainQueue()
        #expect(announced.current == [agent.id], "announced once")
    }

    /// pi answers `get_state` before `get_messages`, and a long history takes a moment to
    /// arrive. A resumed thread served in between would show as a new, empty one.
    @Test func aResumedThreadIsStartingUntilItsHistoryHasArrived() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_HISTORY_BYTES": String(6 * 1024 * 1024)])

        var first: NativeThreadSnapshot?
        try await eventually("pi to serve its thread", timeout: .seconds(30)) {
            let answer = try await pi.request(.snapshot())
            first = answer.snapshotValue
            if first == nil { #expect(answer.failureCode == NativeThreadCode.starting) }
            return first != nil
        }
        let messages = try #require(first).messages
        #expect(messages.contains { $0.blocks.contains { $0.text == "seeded reply" } }, "the first snapshot carries the history")
    }

    /// A pi that exits while it starts (not installed, a broken config) is no endless start: its
    /// thread says why, with the exit code, before and after the app retires its session
    /// (StartProblemTests has every cause).
    @Test func aPiThatExitsWhileStartingSaysWhyWithItsExitCode() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let callbacks = Callbacks(h.server)
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_EXIT": "127"])
        try await eventually("pi to exit") { callbacks.exited(pi.sessionID) }

        for retired in [false, true] {
            if retired { await h.server.retireSession(sessionID: pi.sessionID) }
            let problem = try await pi.request(.snapshot()).snapshotValue?.startProblem
            #expect(problem?.kind == .engineMissing && problem?.exitCode == 127, "retired: \(retired)")
        }
    }

    @Test func aRemovedAgentIsUnavailable() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        #expect(await code { try await h.server.nativeThread(agentID: AgentID(), request: .snapshot()) } == NativeThreadCode.unavailable)
    }

    /// A start that is stuck (its pi does nothing, or no pi came) is told apart from one that works: `native_stalled`, to a
    /// client that reads it. A client that doesn't hears `native_starting` throughout, as before.
    @Test func aStuckStartIsToldFromASlowOneToAClientThatReadsIt() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        try await r.server.enqueue {
            r.server.startStallLimits = StartProgress.Limits(grace: .milliseconds(300), window: .milliseconds(300),
                                                             busyCPU: .milliseconds(10), withoutPi: .milliseconds(300))
        }
        let idle = try await PiAgent.launch(on: r.host, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let busy = try await PiAgent.launch(on: r.host, env: ["STUB_PI_STARTUP_GATE": Self.gate, "STUB_PI_STARTUP_BUSY": "1"])
        let space = try #require(r.server.state.spaces.first)
        let unbound = Fixture.agent(in: space)
        try await r.server.addAgent(unbound.agent, withTab: unbound.tab)
        let client = try await r.typed()
        defer { client.disconnect() }
        let older = try await r.typed(capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.nativeThreadStalledCapability })
        defer { older.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.nativeThreadStalledCapability), "the host says it reads stalls")
        func asked(_ client: RemoteHostClient, _ agent: AgentID) async -> String? {
            await code { try await client.nativeThread(agentID: agent, request: .snapshot()) }
        }

        try await eventually("the idle pi and the missing one to read stuck") {
            let idleCode = await asked(client, idle.agent.id), unboundCode = await asked(client, unbound.agent.id)
            return idleCode == NativeThreadCode.stalled && unboundCode == NativeThreadCode.stalled
        }
        // Past the same grace, polled through a whole window: the pi that works is still only starting.
        let until = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < until {
            let busyCode = await asked(client, busy.agent.id)
            #expect(busyCode == NativeThreadCode.starting, "working, not stuck")
            try await Task.sleep(for: .milliseconds(50))
        }
        let olderIdle = await asked(older, idle.agent.id), olderUnbound = await asked(older, unbound.agent.id)
        #expect(olderIdle == NativeThreadCode.starting && olderUnbound == NativeThreadCode.starting, "an older client hears starting")

        FileManager.default.createFile(atPath: r.host.dir.appendingPathComponent(Self.gate).path, contents: nil)
        try await eventually("both pis to serve") {
            let first = try await client.nativeThread(agentID: idle.agent.id, request: .snapshot()).snapshotValue?.piSessionID
            let second = try await client.nativeThread(agentID: busy.agent.id, request: .snapshot()).snapshotValue?.piSessionID
            return first == "stub-session" && second == "stub-session"
        }
    }

    /// Over TCP the host answers the same codes, and advertises that it does.
    @Test func aRemoteClientSeesStartingFromTheHost() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await PiAgent.launch(on: r.host, env: ["STUB_PI_STARTUP_GATE": Self.gate])
        let space = try #require(r.server.state.spaces.first)
        let unbound = Fixture.agent(in: space)
        try await r.server.addAgent(unbound.agent, withTab: unbound.tab)
        let client = try await r.typed()
        defer { client.disconnect() }

        #expect(client.capabilities.contains(RemoteProtocol.nativeThreadStartingCapability))
        #expect(await code { try await client.nativeThread(agentID: unbound.agent.id, request: .snapshot()) } == NativeThreadCode.starting)
        #expect(await code { try await client.nativeThread(agentID: pi.agent.id, request: .snapshot()) } == NativeThreadCode.starting)

        FileManager.default.createFile(atPath: r.host.dir.appendingPathComponent(Self.gate).path, contents: nil)
        try await eventually("the host's pi to serve the client") {
            try await client.nativeThread(agentID: pi.agent.id, request: .snapshot()).snapshotValue?.piSessionID == "stub-session"
        }
    }
}
