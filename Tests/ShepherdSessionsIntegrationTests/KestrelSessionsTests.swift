import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// What Shepherd does with a thread's conversation, on a thread that runs on Kestrel, for real (`KestrelHost`): reading a stopped
/// thread, copying and searching its transcript, Fork Thread and side chats, moving it to another space and following its folder,
/// an automation's run, and deleting it. Kestrel keeps the conversation (`KestrelSessionFile`); Shepherd never refuses the thread.
@Suite("A Kestrel thread's conversation", .integrationTimeLimit,
       .enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
struct KestrelSessionsTests {
    /// A thread that said "hello" and heard "ok", settled.
    private func conversation(on kestrel: KestrelHost) async throws -> (KestrelThread, NativeThreadSnapshot) {
        let thread = try await kestrel.startThread()
        _ = try await thread.send("hello", from: try await thread.ready())
        let settled = try await thread.settled("the reply") { $0.messages.last?.blocks.last?.text == "ok" }
        return (thread, settled)
    }

    /// The tools Kestrel was offered for `thread`'s next turn, as the scripted provider lists them.
    private func offered(_ thread: KestrelThread, after snapshot: NativeThreadSnapshot) async throws -> [String] {
        _ = try await thread.send("call no_such_tool {}", from: snapshot)
        let reply = try await thread.settled("the tools listed") { $0.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true }
        let text = try #require(reply.messages.last?.blocks.last?.text)
        return text.dropFirst("Not offered: ".count).split(separator: ",").map(String.init)
    }

    /// Starts `agent`'s Kestrel again in `cwd`, as opening its thread does.
    @MainActor
    private func respawn(_ agent: AgentID, in cwd: String, on kestrel: KestrelHost) async throws -> KestrelThread {
        let current = try #require(kestrel.host.server.state.agents.first { $0.id == agent })
        _ = try #require(try await kestrel.host.server.respawnAgent(AgentSpawn(agent: current, cwd: cwd, settings: AgentLaunchSettings())))
        return try kestrel.thread(agent)
    }

    /// A stopped Kestrel thread is read from Kestrel's transcript as a pi thread is from pi's session file: the preview a viewer
    /// gets with no engine running (each message keeping the identity the running thread gave it), Copy Transcript's pages, and
    /// ⌘K's search.
    @Test func aStoppedThreadIsReadCopiedAndFoundFromKestrelsTranscript() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let (thread, before) = try await conversation(on: kestrel)

        let restarted = try await kestrel.restart()
        defer { restarted.stop() }
        let server = restarted.host.server
        let tokenURL = restarted.host.dir.appendingPathComponent("remote-token")
        let port = try server.startRemoteListener(port: 0, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let viewer = RemoteHostClient()
        _ = try await viewer.connect(host: "127.0.0.1", port: port, token: token, clientName: "previews",
                                     capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.nativeThreadPreviewCapability])
        defer { viewer.disconnect() }
        let preview = try #require(try await viewer.nativeThread(agentID: thread.agent.id, request: .snapshot()).snapshotValue)
        #expect(preview.isPreview && preview.supportedActions.isEmpty)
        #expect(preview.messages.map(\.role) == ["user", "assistant"])
        #expect(preview.messages.map { $0.blocks.last?.text } == ["hello", "ok"])
        #expect(preview.messages.map(\.entryID) == before.messages.map(\.entryID), "the rows keep the running thread's ids")
        #expect(preview.model == "fixture/fixture")

        let copied = try #require(try await server.nativeThread(agentID: thread.agent.id, request: .transcriptSnapshot()).snapshotValue)
        #expect(copied.messages.map { "\($0.role): \($0.blocks.first?.text ?? "")" } == ["user: hello", "assistant: ok"])
        let text = KestrelSessionFile.transcriptText(sessionID: thread.agent.effectivePiSessionID, cwd: kestrel.project.path,
                                                     home: kestrel.engine.home, origins: nil)
        #expect(text == "user: hello\n\nassistant: ok")

        let found = await PaletteContentSearch.search(query: "hello", agents: [(thread.agent.id, thread.agent.effectivePiSessionID, kestrel.project.path)],
                                                      sessionsRoot: server.pi.sessionsRoot,
                                                      kestrel: (kestrel.engine.home, [thread.agent.id]))
        #expect(found.map(\.agentID) == [thread.agent.id] && found.first?.snippet == "hello")
        let missing = await PaletteContentSearch.search(query: "nowhere said", agents: [(thread.agent.id, thread.agent.effectivePiSessionID, kestrel.project.path)],
                                                        sessionsRoot: server.pi.sessionsRoot, kestrel: (kestrel.engine.home, [thread.agent.id]))
        #expect(missing.isEmpty)
    }

    /// Fork Thread copies the whole conversation into a new Kestrel session, and the fork goes on from it on Kestrel; the original
    /// is unchanged. A side chat (`/btw`) is such a copy too, asked its question on Kestrel with reading and searching only.
    @Test func aForkAndASideChatContinueTheConversationOnKestrel() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let (thread, before) = try await conversation(on: kestrel)

        let forked = try #require(try KestrelSessionFile.fork(engine: kestrel.engine, sessionID: thread.agent.effectivePiSessionID,
                                                              cwd: kestrel.project.path))
        var config = kestrel.config(model: try #require(thread.agent.modelContinuing(fallback: nil)))
        config.piSessionID = forked
        config.initialName = "hello (fork)"
        let forkID = try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        #expect(server.state.agents.first { $0.id == forkID }?.engine == .kestrel)
        let fork = try kestrel.thread(forkID)
        let copied = try await fork.settled("the forked conversation") { $0.messages.count == 2 && $0.model != nil }
        #expect(copied.messages.map { $0.blocks.last?.text } == ["hello", "ok"])
        _ = try await fork.send("think about it", from: copied)
        _ = try await fork.settled("the fork's own turn") { $0.messages.last?.blocks.last?.text == "thought about it" }
        let original = try await thread.snapshot("the original as it was") { _ in true }
        #expect(original.messages.map(\.entryID) == before.messages.map(\.entryID), "the original is unchanged")

        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: nil, thinking: .off, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        let sideID = try await server.startSideChat(of: thread.agent.id, question: "hello", hosting: hosting)
        let side = try #require(server.state.agents.first { $0.id == sideID })
        #expect(side.engine == .kestrel && side.sideChatOf == thread.agent.id)
        let sideThread = try kestrel.thread(sideID)
        let answered = try await sideThread.settled("the side chat's answer") { $0.messages.count == 4 }
        #expect(answered.messages.map { $0.blocks.last?.text } == ["hello", "ok", "hello", "ok"])
        let tools = Set(try await offered(sideThread, after: answered))
        // `read_output` reads back a long result of its own reads.
        #expect(tools.isSuperset(of: ["read", "search"]) && tools.isSubset(of: ["read", "search", "read_output", "skill"]), "a side chat only reads: \(tools)")
    }

    @Test func nativeHistoryProbeStopsAtTheHeaderAndRecordBounds() throws {
        let dir = try makeScratchDirectory("kestrel-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history")
        // Exercise multiple reads without allocating a production-sized RPC record.
        let limit = 32 * 1024 + 7
        let lf = Data([10])
        let header = Data(repeating: 104, count: KestrelResume.headerBytes - 1)
        let json = Data(#"{"role":"user","content":[{"type":"text","text":"hello"}]}"#.utf8)
        let record = json.dropLast() + Data(repeating: 32, count: limit - json.count) + Data("}".utf8)
        func check(_ data: Data, session: Bool, accepted: Bool, read: Int) throws {
            try data.write(to: file)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            #expect(KestrelResume.hasRecord(in: handle, session: session, recordLimit: limit) == accepted)
            #expect(try handle.offset() == UInt64(read))
        }

        try check(header, session: true, accepted: false, read: header.count)
        try check(header + header, session: true, accepted: false, read: KestrelResume.headerBytes)
        try check(header + Data([104]) + lf + record + lf, session: true, accepted: false, read: KestrelResume.headerBytes)
        for session in [false, true] {
            let prefix = session ? header + lf : Data()
            let bound = prefix.count + limit + 1
            try check(prefix + record + lf, session: session, accepted: true, read: bound)
            try check(prefix + record, session: session, accepted: false, read: bound - 1)
            try check(prefix + record + Data([32]) + lf + record, session: session, accepted: false, read: bound)
            try check(prefix + record + record, session: session, accepted: false, read: bound)
        }
        // The header LF and the first bytes of the record share a chunk.
        let mixed = Data("header\n".utf8) + record + lf
        try check(mixed, session: true, accepted: true, read: mixed.count)
    }

    @Test @MainActor func aKestrelForkRequiresBothFilesThroughLaunch() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let (thread, _) = try await conversation(on: kestrel)
        let cwd = kestrel.project.path
        let fork = try #require(try KestrelSessionFile.fork(engine: kestrel.engine, sessionID: thread.agent.effectivePiSessionID, cwd: cwd))
        var config = kestrel.config()
        config.piSessionID = fork
        let session = try #require(KestrelSessionFile.file(sessionID: fork, cwd: cwd, home: kestrel.engine.home))
        let transcript = KestrelSessionFile.transcript(beside: session)
        for file in [session, transcript] {
            let id = AgentID()
            let admission = try await server.launchAdmission(config, id: id)
            #expect(admission.engine == .kestrel && admission.key != nil)
            let bytes = try Data(contentsOf: file)
            try bytes.write(to: file, options: .atomic) // Same content, different file.
            await #expect(throws: AgentStartFailure.self) {
                _ = try await server.startAdmittedAgent(admission, id: id, launch: .init(), defaultServiceTier: .standard)
            }
            try Data().write(to: file, options: .atomic)
            await #expect(throws: AgentStartFailure.self) {
                _ = try await server.launchAdmission(config, id: id)
            }
            #expect(server.state.agents.map(\.id) == [thread.agent.id])
            try bytes.write(to: file, options: .atomic)
        }
    }

    /// Locate Folder… for a space whose folder moved, and moving a thread to another space, take its conversation along: Kestrel
    /// copies it for the new folder, the thread starts there with all of it, and the old copy goes.
    @Test func itsConversationFollowsALocatedFolderAndAMoveToAnotherSpace() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let (thread, before) = try await conversation(on: kestrel)
        let sessionID = thread.agent.effectivePiSessionID
        let parent = kestrel.project.deletingLastPathComponent()
        func real(_ path: String?) -> String? { path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }

        // The folder moves on disk; Locate Folder… points the space at it, and the conversation follows.
        let located = parent.appendingPathComponent("located", isDirectory: true)
        try FileManager.default.moveItem(at: kestrel.project, to: located)
        let spaceID = thread.agent.spaceID
        try await server.relocateSpaceStoppingThreads(spaceID, to: located.path)
        #expect(real(server.state.spaces.first { $0.id == spaceID }?.path) == real(located.path))
        #expect(KestrelSessionFile.file(sessionID: sessionID, cwd: kestrel.project.path, home: kestrel.engine.home) == nil)
        #expect(KestrelSessionFile.transcriptFile(sessionID: sessionID, cwd: located.path, home: kestrel.engine.home) != nil)
        let found = try await respawn(thread.agent.id, in: located.path, on: kestrel)
        let after = try await found.settled("the conversation in the located folder") { $0.messages.count == 2 && $0.model != nil }
        #expect(after.messages.map(\.entryID) == before.messages.map(\.entryID))

        // Another space: the thread moves there with its conversation.
        let other = parent.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let space = Space(name: "other", path: other.path)
        try await server.addSpace(space)
        #expect(try await server.moveThread(thread.agent.id, to: space.id))
        #expect(KestrelSessionFile.file(sessionID: sessionID, cwd: located.path, home: kestrel.engine.home) == nil)
        #expect(KestrelSessionFile.transcriptFile(sessionID: sessionID, cwd: other.path, home: kestrel.engine.home) != nil)
        let moved = try await respawn(thread.agent.id, in: other.path, on: kestrel)
        let there = try await moved.settled("the conversation in the other space") { $0.messages.count == 2 && $0.model != nil }
        #expect(there.messages.map(\.entryID) == before.messages.map(\.entryID))
        _ = try await moved.send("hello", from: there)
        _ = try await moved.settled("a turn where it is now") { $0.messages.count == 4 }
    }

    /// An automation's run, a loop's step among them, runs on a Kestrel model with the tools pi's would have: an automation's,
    /// the step's own, and none that reach other threads.
    @Test func anAutomationsLoopStepRunsOnKestrelWithItsStepsTools() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let automation = Automation(name: "Kestrel loop", prompt: "Build the change.", cwd: kestrel.project.path,
                                    trigger: .manual, loop: LoopSpec(goal: "Build the change."))
        try await server.addAutomation(automation)
        let stepAgentID = AgentID()
        let now = Date().timeIntervalSince1970
        let cycle = LoopCycle(number: 1, startedAt: now, phase: .building,
                              steps: [LoopStepRecord(step: .build, agentID: stepAgentID, startedAt: now)])
        try await server.enqueue { @Sendable in try server.loopStore.saveCycle(automation.id, cycle) }
        var config = kestrel.config()
        config.isAutomation = true
        config.reservedAgentID = stepAgentID
        config.automationOrigin = AutomationOrigin(automationID: automation.id, loopStep: LoopStepRef(cycleID: cycle.id, step: .build))
        config.initialPrompt = "hello"
        let id = try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
        #expect(server.state.agents.first { $0.id == id }?.engine == .kestrel)
        let run = try kestrel.thread(id)
        let answered = try await run.settled("the run's reply") { $0.messages.last?.blocks.last?.text == "ok" }
        let tools = try await offered(run, after: answered)
        #expect(tools.contains("terminal_open") && tools.contains("notify"))
        #expect(!tools.contains("agent_spawn") && !tools.contains("automation_create"), "a run reaches no other thread")
    }

    /// A host that ends mid-turn (a crash, or the update's restart) leaves the thread's checkpoint: at the next start the turn
    /// goes on where Kestrel's session left it, with no message resent or invented, as a pi thread's does.
    @Test func aTurnTheHostsEndCutShortGoesOnAfterTheRestart() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let thread = try await kestrel.startThread()
        _ = try await thread.send("slow please", from: try await thread.ready())
        _ = try await thread.snapshot("the reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word2") == true }
        }
        // Only what is on disk at that moment: a crash runs no quit callbacks.
        let crash = try makeScratchDirectory("kestrel-crash")
        try FileManager.default.copyItem(at: kestrel.host.stateURL, to: crash.appendingPathComponent("state.json"))
        try FileManager.default.copyItem(at: kestrel.host.dir.appendingPathComponent("agent-recovery"),
                                        to: crash.appendingPathComponent("agent-recovery"))
        kestrel.host.stop(keepFiles: true)

        let next = try ScratchServer(dir: crash)
        next.server.harnesses[.kestrel] = KestrelHarness(kestrel.engine)
        let restarted = KestrelHost(host: next, engine: kestrel.engine, project: kestrel.project, provider: nil, providerInput: nil)
        defer { restarted.stop() }
        #expect(await next.server.agentsNeedingStartupRecovery() == [thread.agent.id])
        let reopened = try await restarted.respawn(thread.agent)
        let continued = try await reopened.settled("the interrupted turn to finish") {
            $0.messages.last?.role == "assistant" && $0.messages.last?.blocks.last?.text.contains("word59") == true
        }
        #expect(continued.messages.filter { $0.role == "user" }.map { $0.blocks.last?.text } == ["slow please"], "nothing resent or invented")
    }

    /// A stopped turn offers Continue, which goes on with it on Kestrel without sending its message again; once taken, the same
    /// checkpoint isn't offered twice.
    @Test func continueGoesOnWithAStoppedTurnOnce() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        let thread = try await kestrel.startThread()
        _ = try await thread.send("slow please", from: try await thread.ready())
        let running = try await thread.snapshot("the reply streaming") { s in
            s.running && s.provisional.contains { $0.role == "assistant" && $0.blocks.first?.text.contains("word1") == true }
        }
        _ = try await thread.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        let stopped = try await thread.settled("the stop with a checkpoint") { $0.checkpointRecovery?.checkpoint != nil }
        #expect(stopped.supportedActions.contains("checkpointRecovery"))
        try await eventually("the stopped turn's capture to finish") {
            try await server.enqueue { server.rpcThread(forAgent: thread.agent.id)?.canRecoverCheckpoint(operationID: UUID()) == true }
        }
        let ready = try await thread.snapshot("the stopped thread") { _ in true }
        let entry = try #require(ready.messages.last { $0.role == "user" }?.entryID)
        let continued = try await thread.request(.retry(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(),
                                                        entryID: entry, checkpoint: ready.checkpointRecovery?.checkpoint))
        #expect(continued.failureCode == nil, "Continue is accepted: \(continued)")
        let finished = try await thread.settled("the continued reply") {
            $0.messages.last?.role == "assistant" && $0.messages.last?.blocks.last?.text.contains("word59") == true
        }
        #expect(finished.messages.filter { $0.role == "user" }.count == 1, "the message isn't sent again")
        #expect(finished.checkpointRecovery?.checkpoint == nil)
    }

    /// A Project's coordinator runs on Kestrel as on pi: it starts on the Project's model, works through the Project's typed
    /// tools and nothing else, and the person's message reaches it.
    @Test func aProjectsCoordinatorRunsOnKestrelWithItsTypedTools() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let server = kestrel.host.server
        server.setProjectsEnabled(true)
        let launched = Locked<AgentID?>(nil)
        server.onProjectRuntimeLaunch = { launch, done in
            Task {
                do {
                    let config = NewAgentConfig(spaceID: launch.spaceID, workingDirectory: launch.cwd, reservedAgentID: launch.agentID,
                                                coordinatorFor: launch.coordinator ? launch.projectID : nil,
                                                model: "kestrel:fixture/fixture", thinking: .off, initialName: launch.name)
                    let id = try await server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
                    launched.withValue { $0 = id }
                    done(.success(id))
                } catch { done(.failure(error)) }
            }
        }
        defer { server.onProjectRuntimeLaunch = nil }
        let space = try #require(server.state.spaces.first)
        guard case .project(let project) = try await server.logicalProjects(.create(projectID: .init(), name: "Checkout", goal: "Speed up checkout",
                                                                                     linkedSpaceIDs: [space.id])) else { throw WireError("no Project") }
        @Sendable func message(_ text: String) async throws -> Project? {
            for _ in 0..<16 {
                let current = try #require(server.state.projects.first { $0.id == project.id })
                do { return try await server.projectRuntime(project.id, expectedRevision: current.revision,
                                                            request: .message(operationID: UUID(), text: text)) }
                catch let error as LogicalProjectsError where ["stale_project", "workspace_changed", "project_busy"].contains(error.code) { continue }
            }
            return nil
        }
        let coordinatorID = try #require(try await message("call project_read {}")?.coordinatorAgentID)
        try await eventually("the coordinator to start") { launched.current == coordinatorID }
        let coordinator = try #require(server.state.agents.first { $0.id == coordinatorID })
        #expect(coordinator.engine == .kestrel && coordinator.coordinatorFor == project.id)
        let thread = try kestrel.thread(coordinatorID)
        let read = try await thread.settled("the coordinator's project_read") { s in
            s.messages.contains { $0.role == "toolResult" && $0.toolName == "project_read" } && s.messages.last?.role == "assistant"
        }
        let result = try #require(read.messages.first { $0.role == "toolResult" && $0.toolName == "project_read" })
        #expect(result.isError != true && result.blocks.map(\.text).joined().contains("Speed up checkout"),
                "it reads its own Project: \(result.blocks.map(\.text))")

        // Nothing but the Project's tools: a terminal tool is no tool of the coordinator's.
        _ = try await message("call terminal_list {}")
        let refused = try await thread.settled("the refused call") { s in
            s.messages.last?.role == "assistant" && s.messages.last?.blocks.last?.text.hasPrefix("Not offered:") == true
        }
        // The scripted provider lists what it was offered: the Project's tools, and nothing else.
        let offered = try #require(refused.messages.last?.blocks.last?.text).dropFirst("Not offered: ".count).split(separator: ",")
        #expect(offered.contains("project_assign") && offered.allSatisfy { $0.hasPrefix("project_") }, "\(offered)")
    }

    /// Deleting a Kestrel thread removes what its launch wrote and leaves its conversation where Kestrel keeps it, as pi's.
    @Test func deletingTheThreadRemovesItsLaunchFiles() async throws {
        let kestrel = try await KestrelHost.launch()
        defer { kestrel.stop() }
        let (thread, _) = try await conversation(on: kestrel)
        let sessionID = thread.agent.effectivePiSessionID
        let prompt = kestrel.engine.home.appendingPathComponent("prompts/\(sessionID).md")
        #expect(FileManager.default.fileExists(atPath: prompt.path))
        try await kestrel.host.server.deleteAgent(thread.agent.id)
        #expect(!FileManager.default.fileExists(atPath: prompt.path))
        #expect(KestrelSessionFile.transcriptFile(sessionID: sessionID, cwd: kestrel.project.path, home: kestrel.engine.home) != nil)
    }
}
