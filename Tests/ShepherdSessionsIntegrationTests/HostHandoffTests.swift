import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The host becoming the next build with its work still running (`HostHandoff`). `execve` can't be used inside a test process, so
/// a second server stands for the next build: it gets what one would, this same process's children and descriptors and the state
/// read back from its file, while the first is frozen where the `execve` would leave it.
@Suite("Host hand-over", .integrationTimeLimit)
struct HostHandoffTests {
    /// The servers that were handed over from: frozen for good, so never let go either.
    static let frozen = Locked<[ScratchServer]>([])

    /// An error thrown out of an exit test only traps; this says what it was.
    static func reported(_ body: () async throws -> Void) async {
        do { try await body() } catch { Issue.record(error) }
    }

    /// How often the stub's `slow` reply is in the conversation, complete: it pauses after "Hello line sep".
    static func wholeReplies(_ snapshot: NativeThreadSnapshot) -> Int {
        snapshot.messages.filter { $0.role == "assistant" && $0.blocks.contains { $0.text == "Hello line\u{2028}sep world" } }.count
    }

    /// Freezes `old` (never stop it after) and starts the server that takes over from it. `edit` changes what crosses, for a
    /// build that hands over less.
    static func handOver(_ old: ScratchServer, configure: @Sendable (SessionServer) -> Void = { _ in },
                         editRaw: ((inout [String: Any]) -> Void)? = nil,
                         edit: (inout HostHandoff) -> Void = { _ in }) async throws -> ScratchServer {
        let written = Locked<Int32>(-1)
        frozen.withValue { $0.append(old) }
        try await eventually("an instant the host can hand over at: \(await old.server.enqueueValue { old.server.handoffBlocker } ?? "none")") {
            await old.server.enqueueValue {
                guard let handoff = old.server.makeHandoff(), let fd = try? handoff.write(in: old.dir) else { return }
                written.withValue { $0 = fd }
                // The process would be another program here: nothing of this server runs again.
                old.server.queue.async { while true { sleep(1000) } }
            }
            return written.current >= 0
        }
        unlink(old.socketPath)
        let fd = written.current
        if let editRaw {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data = try #require(try file.readToEnd())
            guard var raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SessionServerError.conflict("hand-over test fixture was not an object")
            }
            editRaw(&raw)
            let rewritten = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
            guard ftruncate(fd, 0) == 0 else { throw SessionServerError.system(call: "ftruncate", errno: errno) }
            guard lseek(fd, 0, SEEK_SET) >= 0 else { throw SessionServerError.system(call: "lseek", errno: errno) }
            var offset = 0
            while offset < rewritten.count {
                let count = rewritten.withUnsafeBytes { bytes -> Int in
                    guard let base = bytes.baseAddress else { return 0 }
                    return Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                }
                guard count > 0 else { throw SessionServerError.system(call: "write", errno: errno) }
                offset += count
            }
            _ = lseek(fd, 0, SEEK_SET)
        }
        var handoff = try HostHandoff.read(fd)
        edit(&handoff)
        // The new build runs against the same scratch home, including its managed harness installations.
        let next = try ScratchServer(dir: old.dir, pi: old.server.pi, adopting: handoff)
        configure(next.server)
        await next.server.adoptHandoff()
        return next
    }

    /// An update while an agent writes its reply, a shell runs and an app serves: each is the same process afterwards, the reply
    /// goes on where it was, the terminal keeps its screen and answers, and the agent was sent nothing it wasn't already due.
    @Test func aRunningTurnATerminalAndAnAppGoOnInTheNextBuild() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let old = try ScratchServer.fresh()
            let pi = try await PiAgent.launch(on: old)
            _ = try await pi.send("slow", from: try await pi.ready())
            let streaming = try await pi.snapshot("the reply streaming") { $0.running && !$0.provisional.isEmpty }
            let shell = try await old.shell("echo before; while read line; do echo \"got $line\"; done")
            try await old.waitForScreen(shell.id, toContain: "before")
            old.server.apps.setLauncher(["/bin/sh", "-c"])
            let key = AppKey(scope: .mac, name: "Docs")
            old.server.apps.start(key, command: "echo up; sleep 60", directory: old.dir.path)
            try await eventually("the app's output") { await old.server.apps.lines(key, tail: 5).contains("up") }
            let status = try ExtensionClient(path: old.socketPath)
            defer { status.closeConnection() }
            try status.send(.setAgentStatus(agentID: pi.agent.id, status: .working))
            try await eventually("the agent to read working") { old.server.state.agents.first?.status == .working }
            let enginePID = try await pi.thread { $0.session.processIdentifier }
            let prompts = pi.stdin("prompt").count

            let next = try await HostHandoffTests.handOver(old)
            defer { next.stop() }
            let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
            #expect(next.server.state.agents.first?.status == .working, "nothing was settled")
            #expect(try await after.thread { $0.session.processIdentifier } == enginePID, "the same engine process")
            let resumed = try await after.snapshot("the thread, still running") { $0.running && !$0.provisional.isEmpty }
            #expect(resumed.piSessionID == streaming.piSessionID)
            #expect(resumed.provisional.last?.blocks.first?.text == streaming.provisional.last?.blocks.first?.text, "the half-written reply is still there")

            for pause in 1...4 { after.release(pause) }
            let settled = try await after.snapshot("the turn to finish") { !$0.running && $0.provisional.isEmpty }
            #expect(HostHandoffTests.wholeReplies(settled) == 1, "the reply written across the update is there once, whole")
            #expect(after.stdin("prompt").count == prompts, "no message was sent to go on")

            #expect(await next.screen(shell.id).contains("before"))
            next.server.write(sessionID: shell.id, data: Data("hello\n".utf8))
            try await next.waitForScreen(shell.id, toContain: "got hello")
            #expect(await next.server.apps.snapshots()[key]?.status.isLive == true)
            #expect(await next.server.apps.lines(key, tail: 5).contains("up"))

            // The agent's extension connection never closed: its next report is heard on it.
            try status.send(.setAgentStatus(agentID: pi.agent.id, status: .idle))
            try await eventually("the report on the kept connection") { next.server.state.agents.first?.status == .idle }
            // The next build owns the workspace and reaps what it was handed.
            _ = try await after.send("hello again", from: settled)
            _ = try await after.snapshot("a new turn") { !$0.running && $0.messages.count > settled.messages.count }
            kill(enginePID, SIGKILL)
            try await eventually("the adopted engine's exit to be seen") { await next.server.sessionInfo(sessionID: pi.sessionID)?.isAlive != true }
            }
        }
    }

    /// The build before posted the open question's banner, and it may have been dismissed: the next one posts only new ones.
    @Test func anOpenQuestionsBannerIsNotPostedAgainByTheNextBuild() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let old = try ScratchServer.fresh()
            let pi = try await PiAgent.launch(on: old)
            _ = try await pi.send("select", from: try await pi.ready())
            try await eventually("the question") { old.server.state.agents.first?.waitingOn == "Pick one" }

            let next = try await HostHandoffTests.handOver(old)
            defer { next.stop() }
            let posted = Locked<[String]>([])
            let removed = Locked<[String]>([])
            let banners = await MainActor.run {
                let banners = ThreadBanners(server: next.server, state: { next.server.state }, sink: .init(
                    post: { banner in posted.withValue { $0.append(banner.subtitle ?? "") } },
                    remove: { ids in removed.withValue { $0.append(contentsOf: ids) } },
                    isWatching: { _ in false }, notifyOnTurnFinished: { false }))
                banners.observeServer()
                return banners
            }
            defer { withExtendedLifetime(banners) {} }
            try await next.server.renameAgent(pi.agent.id, to: "Renamed")
            await drainMainQueue()
            let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
            let asking = try await after.snapshot("the same question") { !$0.dialogs.isEmpty }
            #expect(posted.current.isEmpty)

            let dialog = try #require(asking.dialogs.first)
            _ = try await after.request(.answer(expectedSessionID: asking.piSessionID, generation: asking.generation,
                                                operationID: UUID(), dialogID: dialog.id, answer: .select(value: "Allow")))
            try await eventually("the answered banner to come down") {
                removed.current.contains(AgentBanners.identifier("question", .agent(pi.agent.id)))
            }
            _ = try await after.send("select", from: try await after.snapshot("the answered turn to settle") { !$0.running && $0.dialogs.isEmpty })
            try await eventually("a new question still posts") { posted.current == ["Question"] }
            }
        }
    }

    /// Two agents in one checkout and a file the person saves, all in one turn each that runs through the update. `logged` false
    /// is a build that hands no writer log over.
    static func twoWritersAcrossAHandOver(logged: Bool) async throws {
        let t = try await ChangesTurnTests.sharedCheckout(files: ["a.txt": "a\n", "b.txt": "b\n", "c.txt": "c\n"], prompts: [
            "edit a": [ChangesTurnTests.hold("a-edit"), ChangesTurnTests.write("a.txt"), ChangesTurnTests.hold("a-end")],
            "edit b": [ChangesTurnTests.hold("b-edit"), ChangesTurnTests.write("b.txt"), ChangesTurnTests.hold("b-end")],
        ])
        try await t.start(t.a, "edit a")
        try await t.start(t.b, "edit b")
        try t.repo.write("a.txt", "a edited\n")
        try t.repo.write("b.txt", "b edited\n")
        t.open("a-edit")
        t.open("b-edit")
        try await t.calls(t.a, 1)
        try await t.calls(t.b, 1)
        let save = t.changes.beginWrite(absolute: [t.repo.url.appendingPathComponent("c.txt").path])
        try t.repo.write("c.txt", "saved by the person\n")
        t.changes.endWrite(save)

        let next = try await handOver(t.host, edit: { if !logged { $0.writers = nil } })
        defer { next.stop() }
        let after = ChangesTurnTests.Shared(host: next, repo: t.repo,
                                            a: PiAgent(host: next, agent: t.a.agent, sessionID: t.a.sessionID, log: t.a.log),
                                            b: PiAgent(host: next, agent: t.b.agent, sessionID: t.b.sessionID, log: t.b.log))
        after.open("a-end")
        let first = try await after.settled(after.a)
        if logged {
            #expect(first.files.map(\.path) == ["a.txt"] && first.canUndo)
            _ = try await after.changes.undoTurn(agentID: after.a.agent.id, turnID: first.id)
            #expect(after.repo.read("a.txt") == "a\n")
        } else {
            #expect(first.files.isEmpty && !first.canUndo, "who wrote what is unknown, so the turn claims nothing")
            await #expect(throws: ChangesError.self) { _ = try await after.changes.undoTurn(agentID: after.a.agent.id, turnID: first.id) }
            #expect(after.repo.read("a.txt") == "a edited\n")
        }
        #expect(after.repo.read("b.txt") == "b edited\n" && after.repo.read("c.txt") == "saved by the person\n")

        after.open("b-end")
        let second = try await after.settled(after.b)
        #expect(second.files.map(\.path) == (logged ? ["b.txt"] : []))
    }

    @Test func turnsRunningThroughAnUpdateStillOwnOnlyTheirOwnFiles() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported { try await HostHandoffTests.twoWritersAcrossAHandOver(logged: true) }
        }
    }

    @Test func turnsFromABuildThatHandsNoWriterLogOverOwnNothing() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported { try await HostHandoffTests.twoWritersAcrossAHandOver(logged: false) }
        }
    }

    /// A suggested prompt crosses an update: the next build shows it and asks the model for nothing until another turn ends.
    @Test func aSuggestedPromptGoesOnWithoutAskingAgain() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let asks = Locked<Int>(0)
            let suggest: @Sendable (SessionServer) -> Void = { server in
                server.promptSuggester = { _ in "Suggestion \(asks.withValue { $0 += 1; return $0 })" }
                server.setPromptSuggestions(true, model: "")
            }
            let old = try ScratchServer.fresh()
            suggest(old.server)
            let pi = try await PiAgent.launch(on: old)
            _ = try await pi.send("tools:0 add refund events", from: try await pi.ready())
            _ = try await pi.snapshot("the suggestion") { $0.suggestedPrompt == "Suggestion 1" }

            let next = try await HostHandoffTests.handOver(old, configure: suggest)
            defer { next.stop() }
            let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
            let resumed = try await after.snapshot("the same suggestion") { $0.suggestedPrompt != nil && $0.messages.contains { $0.role == "assistant" } }
            #expect(resumed.suggestedPrompt == "Suggestion 1")
            _ = try await after.send("tools:0 more", from: resumed)
            let settled = try await after.snapshot("the next turn's suggestion") { !$0.running && $0.suggestedPrompt != nil && $0.suggestedPrompt != "Suggestion 1" }
            #expect(settled.suggestedPrompt == "Suggestion 2" && asks.current == 2, "the update itself asked for none")
            }
        }
    }

    /// A harness the threads below can move to, served by the stub.
    static let otherHarness: @Sendable (SessionServer) -> Void = { server in
        server.harnesses = [.kestrel: StubbedHarness(id: .kestrel)]
        server.setHarnesses(["kestrel": true])
    }

    /// A pi thread at rest that can move to that harness, and the connection its helper's row is published on.
    static func threadWithAHelper() async throws -> (host: ScratchServer, pi: PiAgent, helpers: ExtensionClient, idle: NativeThreadSnapshot) {
        try StubPi.installAsEngine()
        let host = try ScratchServer.fresh()
        otherHarness(host.server)
        let pi = try await PiAgent.launch(on: host)
        try await pi.bindPane()
        return (host, pi, try ExtensionClient(path: host.socketPath), try await pi.ready())
    }

    /// The finished helper's row, with whether pi still holds its result.
    static func publishFinishedHelper(of pi: PiAgent, on helpers: ExtensionClient, resultPending: Bool) async throws {
        try helpers.send(.setAgentChildren(agentID: pi.agent.id, children: [ChildRun(runID: "helper", label: "Helper", state: "complete")],
                                           resultPending: resultPending))
        try await eventually("the result's flag to be \(resultPending)") {
            try await pi.thread { $0.childResultPending == resultPending && $0.subagents.count == 1 }
        }
    }

    static func pickOtherHarness(_ pi: PiAgent, from s: NativeThreadSnapshot) async throws {
        let result = try await pi.request(.setModel(expectedSessionID: s.piSessionID, generation: s.generation,
                                                    operationID: UUID(), model: "kestrel:fixture/fixture"))
        #expect(result.failureCode == nil, "\(result)")
    }

    static func moved(_ pi: PiAgent) async throws {
        try await eventually("the thread to move", timeout: .seconds(60)) {
            pi.server.state.agents.first { $0.id == pi.agent.id }?.engine == .kestrel
        }
    }

    /// pi reports a held result only when that changes: the next build still knows of it, and stops the run for a waiting
    /// move at no boundary before the run has taken it.
    @Test func aHelpersHeldResultStillKeepsAMoveFromStoppingTheRunInTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let (old, pi, helpers, idle) = try await HostHandoffTests.threadWithAHelper()
            _ = try await pi.send("slow", from: idle)
            let running = try await pi.snapshot("the reply streaming") { $0.running && !$0.provisional.isEmpty }
            try await HostHandoffTests.pickOtherHarness(pi, from: running)
            try await HostHandoffTests.publishFinishedHelper(of: pi, on: helpers, resultPending: true)

            let next = try await HostHandoffTests.handOver(old, configure: HostHandoffTests.otherHarness)
            defer { next.stop() }
            let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
            let resumed = try await after.snapshot("the thread, still running") { $0.running }
            let agentID = pi.agent.id, sessionID = resumed.piSessionID
            let early = await next.server.enqueueValue { next.server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
            #expect(!early, "pi's boundary would stop the run before it takes the result")

            try await HostHandoffTests.publishFinishedHelper(of: after, on: helpers, resultPending: false)
            let held = await next.server.enqueueValue { next.server.holdForHarnessSwitch(agentID, piSessionID: sessionID, park: (-1, 0)) }
            #expect(held, "the move itself crossed the update")
            try await HostHandoffTests.moved(after)
            }
        }
    }

    /// A move an idle thread's helper holds is asked about every second, which the update ends: the next build asks on.
    @Test func anIdleThreadsWaitingMoveGoesOnInTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let (old, pi, helpers, idle) = try await HostHandoffTests.threadWithAHelper()
            let children = try ExtensionClient(path: old.socketPath)
            try children.send(.helloChildren(agentID: pi.agent.id))
            try await HostHandoffTests.publishFinishedHelper(of: pi, on: helpers, resultPending: true)
            try await HostHandoffTests.pickOtherHarness(pi, from: idle)
            #expect(try await children.reply() == .parentInput(waiting: false, moving: true))

            // What the first build asked before it was frozen is read ahead of the next one's start.
            let next = try await HostHandoffTests.handOver(old, configure: HostHandoffTests.otherHarness) { _ in
                while (try? children.readReply(timeout: .milliseconds(50))) != nil {}
            }
            defer { next.stop() }
            let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
            #expect(try await children.reply() == .parentInput(waiting: false, moving: true), "pi is asked for the result again")
            let started = await next.server.enqueueValue { next.server.harnessSwitches[pi.agent.id]?.started }
            #expect(started == false, "the result has not reached the thread")

            try await HostHandoffTests.publishFinishedHelper(of: after, on: helpers, resultPending: false)
            try await HostHandoffTests.moved(after)
            #expect(pi.stdin("prompt").isEmpty)
            }
        }
    }

    /// What the program before told the one after it, beside the hand-over itself.
    struct Note: Codable {
        static let key = "SHEPHERD_TEST_HANDOFF"
        var dir: String
        var agent: Agent
        var session: SessionID
        var log: String
        var engine: pid_t
        var shell: SessionID
        var host: pid_t
    }

    /// The real thing: a host process with a turn and a shell running is replaced by another program (`execve`), which goes on
    /// with both under the same pid. The other program is this test bundle again, running `theProgramAfterGoesOn` alone.
    @Test func aHostProcessReplacedByAnotherProgramKeepsItsAgentAndShell() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let old = try ScratchServer.fresh()
            let pi = try await PiAgent.launch(on: old)
            _ = try await pi.send("slow", from: try await pi.ready())
            _ = try await pi.snapshot("the reply streaming") { $0.running && !$0.provisional.isEmpty }
            let shell = try await old.shell("echo before; while read line; do echo \"got $line\"; done")
            try await old.waitForScreen(shell.id, toContain: "before")
            let note = Note(dir: old.dir.path, agent: pi.agent, session: pi.sessionID, log: pi.log.path,
                            engine: try await pi.thread { $0.session.processIdentifier }, shell: shell.id, host: getpid())
            setenv(Note.key, String(decoding: try JSONEncoder().encode(note), as: UTF8.self), 1)
            var arguments = Array(CommandLine.arguments.dropFirst())
            while let index = arguments.firstIndex(of: "--filter") { arguments.removeSubrange(index...min(index + 1, arguments.count - 1)) }
            arguments += ["--filter", "HostHandoffTests/theProgramAfterGoesOn"]
            let program = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
            let next = arguments
            try await eventually("the process to be replaced") {
                await old.server.enqueueValue {
                    guard let handoff = old.server.makeHandoff() else { return }
                    let error = handoff.replaceProcess(with: program, arguments: next, directory: old.dir)
                    FileHandle.standardError.write(Data("not replaced: \(error)\n".utf8))
                    _exit(EXIT_FAILURE)
                }
                return false
            }
            }
        }
    }

    /// Runs only as the program `aHostProcessReplacedByAnotherProgramKeepsItsAgentAndShell` becomes.
    @Test(.enabled(if: getenv(Note.key) != nil, "runs inside the process another test replaces"))
    func theProgramAfterGoesOn() async throws {
        let note = try JSONDecoder().decode(Note.self, from: Data(String(cString: try #require(getenv(Note.key))).utf8))
        #expect(getpid() == note.host)
        let next = try ScratchServer(dir: URL(fileURLWithPath: note.dir, isDirectory: true), adopting: try #require(HostHandoff.received))
        defer { next.stop() }
        await next.server.adoptHandoff()
        let pi = PiAgent(host: next, agent: note.agent, sessionID: note.session, log: URL(fileURLWithPath: note.log))
        #expect(try await pi.thread { $0.session.processIdentifier } == note.engine)
        _ = try await pi.snapshot("the reply, still being written") { $0.running && !$0.provisional.isEmpty }
        for pause in 1...4 { pi.release(pause) }
        let settled = try await pi.snapshot("the turn to finish") { !$0.running && $0.provisional.isEmpty }
        #expect(HostHandoffTests.wholeReplies(settled) == 1, "the reply written across the update is there once, whole")
        #expect(pi.stdin("prompt").count == 1, "nothing was sent to go on")
        #expect(await next.screen(note.shell).contains("before"))
        next.server.write(sessionID: note.shell, data: Data("hello\n".utf8))
        try await next.waitForScreen(note.shell, toContain: "got hello")
        kill(note.engine, SIGKILL)
        try await eventually("the engine's exit to be reaped") { await next.server.sessionInfo(sessionID: note.session)?.isAlive != true }
    }

    /// A Kestrel thread waiting on a person: the question stays open through the update and its answer reaches the model once.
    @Test(.enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
    func anOpenQuestionIsAnsweredInTheNextBuild() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let kestrel = try await KestrelHost.launch()
            let thread = try await kestrel.startThread()
            _ = try await thread.send(#"call ask_user {"question":"Which color?","options":["Red","Blue"]}"#, from: try await thread.ready())
            let asking = try await thread.snapshot("the question") { !$0.dialogs.isEmpty }

            let next = try await HostHandoffTests.handOver(kestrel.host) { $0.harnesses[.kestrel] = KestrelHarness(kestrel.engine) }
            let updated = KestrelHost(host: next, engine: kestrel.engine, project: kestrel.project, provider: kestrel.provider, providerInput: kestrel.providerInput)
            defer { updated.stop() }
            let after = try updated.thread(thread.agent.id)
            let still = try await after.snapshot("the same question") { !$0.dialogs.isEmpty }
            #expect(still.dialogs.map(\.id) == asking.dialogs.map(\.id))
            let dialog = try #require(still.dialogs.first)
            #expect(try await after.request(.answer(expectedSessionID: still.piSessionID, generation: still.generation, operationID: UUID(),
                                                    dialogID: dialog.id, answer: .input(value: "Red"))).failureCode == nil)
            let settled = try await after.settled("the answer reaching the model") { $0.messages.last?.blocks.last?.text == "The person answered: Red" }
            #expect(settled.messages.filter { $0.role == "question" }.count == 1)
            }
        }
    }

    /// A Kestrel thread whose build hid a tool this one offers directly is offered it after the update.
    @Test(.enabled(if: StagedPiEngine.found != nil, "stage the engine: python3 scripts/pi_engine.py stage"))
    func aToolNoLongerDeferredIsOfferedByTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
            let kestrel = try await KestrelHost.launch()
            var launch = AgentLaunchSettings()
            launch.deferTools = true
            let thread = try await kestrel.startThread(launch: launch)
            _ = try await thread.ready()
            // As the build before left it: `hook_propose` hidden from direct calls.
            let hidden = Locked<Set<String>>([])
            await kestrel.host.server.enqueueValue {
                guard let features = kestrel.host.server.rpcThread(forAgent: thread.agent.id)?.kestrelFeatures,
                      var names = features.handoff.sentHidden else { return }
                names.insert("hook_propose")
                features.send("set_hidden_tools", ["names": .array(names.sorted().map(JSONValue.string))])
                hidden.withValue { $0 = names }
            }
            #expect(!hidden.current.isEmpty)

            let next = try await HostHandoffTests.handOver(kestrel.host) { $0.harnesses[.kestrel] = KestrelHarness(kestrel.engine) }
                edit: { handoff in
                    for index in handoff.agents.indices { handoff.agents[index].features?.sentHidden = hidden.current }
                }
            let updated = KestrelHost(host: next, engine: kestrel.engine, project: kestrel.project, provider: kestrel.provider, providerInput: kestrel.providerInput)
            defer { updated.stop() }
            let after = try updated.thread(thread.agent.id)
            _ = try await after.send("call hook_propose {}", from: try await after.ready())
            let settled = try await after.settled("the answer") {
                $0.messages.last?.role == "assistant" && $0.messages.last?.blocks.last?.text.isEmpty == false
            }
            let answer = settled.messages.last?.blocks.last?.text ?? ""
            #expect(!answer.hasPrefix("Not offered:"), "\(answer)")
            }
        }
    }

    /// A helper the host runs for a Kestrel thread: the next build reads on where this one stopped, mid-frame, and sees it exit.
    @Test func aHelpersProcessIsReadOnByTheNextBuild() async throws {
        let dir = try makeScratchDirectory("handoff-helper")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = #"printf '{"n":1}\n{"n":'; read go; printf '2}\n'; exit 3"#
        let old = ChildProcess(argv: ["/bin/sh", "-c", script], environment: [:], cwd: dir.path)
        let first = Locked<[Int]>([]), second = Locked<[Int]>([]), exit = Locked<Int32?>(nil)
        old.onFrame = { frame in first.withValue { $0.append(frame["n"] as? Int ?? -1) } }
        try old.start()
        try await eventually("the first frame") { first.current == [1] }
        let handed = Locked<ChildProcess.Handoff?>(nil)
        try await eventually("the helper between two reads, with half a frame") {
            guard let value = old.handoff() else { return false }
            guard !value.parts.isEmpty else { old.resumeAfterHandoff(); return false }
            handed.withValue { $0 = value }
            return true
        }
        let next = ChildProcess(adopting: try #require(handed.current))
        next.onFrame = { frame in second.withValue { $0.append(frame["n"] as? Int ?? -1) } }
        try next.start()
        #expect(next.isRunning)
        next.send(["go": true])
        try await eventually("the rest of the frame") { second.current == [2] }
        #expect(first.current == [1])
    }

    /// An app that closed its output (`exec server >log 2>&1`) has no descriptor to hand over: the number may be another
    /// file's by now. It runs on, and its exit is still seen.
    @Test func anAppThatClosedItsOutputIsHandedOverWithoutADescriptor() async throws {
        let dir = try makeScratchDirectory("handoff-app")
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = AppProcesses()
        old.setLauncher(["/bin/sh", "-c"])
        let quiet = AppKey(scope: .mac, name: "Quiet"), loud = AppKey(scope: .mac, name: "Loud")
        old.start(quiet, command: "exec sleep 60 >/dev/null 2>&1", directory: dir.path)
        old.start(loud, command: "echo up; exec sleep 60", directory: dir.path)
        defer { old.stopAll() }
        try await eventually("the loud app's output") { await old.lines(loud, tail: 1) == ["up"] }
        try await eventually("a hand-over of both, only the loud one with a descriptor") {
            guard let handed = old.handoff() else { return false }
            old.resumeAfterHandoff()
            let quiet = handed.live.first { $0.name == "Quiet" }, loud = handed.live.first { $0.name == "Loud" }
            return quiet != nil && quiet?.reader == nil && loud?.reader != nil
        }
        let apps = await old.snapshots()
        #expect(apps[quiet]?.status.isLive == true && apps[loud]?.status.isLive == true, "a hand-over that didn't happen changes nothing")
    }

    /// An app that crashed or never started still says why in the next build, with its output.
    @Test func whatAnEndedAppSaidIsStillThereInTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                old.server.apps.setLauncher(["/bin/sh", "-c"])
                let crashed = AppKey(scope: .mac, name: "Docs"), unstarted = AppKey(scope: .mac, name: "Site")
                old.server.apps.start(crashed, command: "echo boom; exit 1", directory: old.dir.path)
                old.server.apps.start(unstarted, command: "true", directory: old.dir.appendingPathComponent("gone").path)
                try await eventually("the app to crash") { await old.server.apps.snapshots()[crashed]?.status == .exited(1) }
                let before = await old.server.apps.snapshots()

                let next = try await HostHandoffTests.handOver(old)
                defer { next.stop() }
                let after = await next.server.apps.snapshots()
                #expect(after[crashed]?.status == .exited(1))
                #expect(after[crashed]?.command == "echo boom; exit 1")
                #expect(await next.server.apps.lines(crashed, tail: 5) == ["boom"])
                #expect(after[unstarted]?.status == before[unstarted]?.status && after[unstarted] != nil)
            }
        }
    }

    /// What the server holds for its agents beside their threads crosses too: a message on its way from another thread, and one
    /// typed for an agent whose engine never started.
    @Test func messagesTheServerHoldsAreStillThereInTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let pi = try await PiAgent.launch(on: old)
                _ = try await pi.ready()
                let item = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "typed before it started", sentAt: 0), images: [])
                let waiting = AgentID()
                let connection = try ExtensionClient(path: old.socketPath)
                defer { connection.closeConnection() }
                try connection.send(.helloAgent(agentID: pi.agent.id))
                try await eventually("the message to go out") { await old.server.pushMessage(toAgent: pi.agent.id, text: "from another thread", delivery: .report) }
                await old.server.enqueueValue {
                    old.server.waitingForPi[waiting] = [item]
                    old.server.continueOnSwitchedAccount.insert(pi.agent.id)
                }
                let next = try await HostHandoffTests.handOver(old)
                defer { next.stop() }
                let held = await next.server.enqueueValue { next.server.heldForHandoff }
                #expect(held.deliveries.map(\.text) == ["from another thread"])
                #expect(held.deliveries.first?.fd != nil, "on the connection it went out on")
                #expect(held.waitingForEngine[waiting]?.map(\.entry.text) == ["typed before it started"])
                #expect(held.continueOnSwitchedAccount == [pi.agent.id])
            }
        }
    }

    @Test func queuedOrchestratorContinuationDoesNotGainAuthorityInTheNextBuild() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let pi = try await PiAgent.launch(on: old)
                _ = try await pi.ready()
                let authorizationID = UUID()
                let messageID = UUID()
                let text = "queued orchestrator continuation"
                await old.server.enqueueValue {
                    guard let thread = old.server.rpcThread(forAgent: pi.agent.id) else { return }
                    thread.queuedAuthorizations[authorizationID] = { true }
                    thread.items.append(RPCThreadState.QueueItem(
                        entry: NativeQueuedMessage(id: messageID, text: text, sentAt: Date().timeIntervalSince1970 * 1000),
                        images: [], authorizationIDs: [authorizationID]))
                    thread.commit()
                }
                let next = try await HostHandoffTests.handOver(old)
                defer { next.stop() }
                let after = PiAgent(host: next, agent: pi.agent, sessionID: pi.sessionID, log: pi.log)
                _ = try await after.ready()
                await next.server.enqueueValue { next.server.rpcThread(forAgent: pi.agent.id)?.drainIfReady() }
                let snapshot = try await after.snapshot()
                #expect(!snapshot.messages.contains { message in
                    message.blocks.contains { $0.text.contains(text) }
                })
                #expect(snapshot.queue?.items.contains { $0.id == messageID } == true,
                        "uncertain authorization stays queued for a person to inspect")
                #expect(snapshot.queue?.paused == true)
                #expect(snapshot.queue?.notice?.localizedCaseInsensitiveContains("authorization") == true)
            }
        }
    }

    /// Held sends from remote clients cross the hand-over as fail-closed markers (their checks can't);
    /// local held sends cross unmarked. A hand-over from a build without the marker still reads.
    @Test func heldRemoteSendsCrossTheHandoverMarked() async throws {
        let host = try ScratchServer.fresh()
        let remoteOp = UUID(), changedOp = UUID(), localOp = UUID(), agent = AgentID()
        let otherAgent = AgentID()
        var remoteItem = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: remoteOp, text: "remote", sentAt: 0), images: [])
        remoteItem.operationFingerprint = RPCThreadState.heldSendFingerprint(remoteItem)
        var changedItem = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: changedOp, text: "remote changed in transit", sentAt: 0), images: [])
        changedItem.operationFingerprint = RPCThreadState.heldSendFingerprint(changedItem)
        let imageOp = UUID()
        let originalImage = NativeImage(mimeType: "image/png", data: Data([1, 2, 3]), name: "remote.png")
        var imageItem = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: imageOp, text: "remote image", images: [
            NativeQueuedImage(mimeType: originalImage.mimeType, name: originalImage.name)
        ], sentAt: 0), images: [originalImage])
        imageItem.operationFingerprint = RPCThreadState.heldSendFingerprint(imageItem)
        let localItem = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: localOp, text: "local", sentAt: 0), images: [])
        let collidingLocalItem = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: remoteOp, text: "local in another thread", sentAt: 0), images: [])
        let remoteFingerprint = RPCThreadState.heldSendFingerprint(remoteItem)
        await host.server.enqueueValue {
            host.server.waitingForPi[agent] = [remoteItem, changedItem, imageItem, localItem]
            host.server.waitingForPi[otherAgent] = [collidingLocalItem]
            host.server.waitingForPiAuthorizations[SessionServer.WaitingForPiSendKey(agentID: agent, operationID: remoteOp)] =
                RPCThreadState.HeldTransportAuthorization(fingerprint: remoteFingerprint, check: { true })
            host.server.waitingForPiAuthorizations[SessionServer.WaitingForPiSendKey(agentID: agent, operationID: changedOp)] =
                RPCThreadState.HeldTransportAuthorization(fingerprint: RPCThreadState.heldSendFingerprint(changedItem), check: { true })
            host.server.waitingForPiAuthorizations[SessionServer.WaitingForPiSendKey(agentID: agent, operationID: imageOp)] =
                RPCThreadState.HeldTransportAuthorization(fingerprint: RPCThreadState.heldSendFingerprint(imageItem), check: { true })
        }
        let held = await host.server.enqueueValue { host.server.heldForHandoff }
        #expect(held.remoteHeld == [remoteOp, changedOp, imageOp])
        #expect(held.remoteHeldByThread?.count == 3)
        #expect(Set(held.remoteHeldByThread?.map(\.agentID) ?? []) == [agent])
        #expect(Set(held.remoteHeldByThread?.map(\.operationID) ?? []) == [remoteOp, changedOp, imageOp])
        #expect(held.remoteHeldByThread?.first { $0.operationID == remoteOp }?.fingerprint == remoteFingerprint)
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(held)) as? [String: Any])
        raw.removeValue(forKey: "remoteHeld")
        raw.removeValue(forKey: "remoteHeldByThread")
        let old = try JSONDecoder().decode(HostHandoff.Held.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(old.remoteHeld == nil)
        #expect(old.remoteHeldByThread == nil)

        let adopted = try await HostHandoffTests.handOver(host, edit: {
            $0.held.waitingForEngine[agent]?[1].entry.text = "changed after its remote authorization"
            $0.held.waitingForEngine[agent]?[2].images[0].data = Data([9, 8, 7])
        })
        defer { adopted.stop() }
        let adoptedState = await adopted.server.enqueueValue {
            let waiting = adopted.server.waitingForPi[agent] ?? []
            let exactKey = SessionServer.WaitingForPiSendKey(agentID: agent, operationID: remoteOp)
            let changedKey = SessionServer.WaitingForPiSendKey(agentID: agent, operationID: changedOp)
            let imageKey = SessionServer.WaitingForPiSendKey(agentID: agent, operationID: imageOp)
            let exact = adopted.server.waitingForPiAuthorizations[exactKey]
            let changed = adopted.server.waitingForPiAuthorizations[changedKey]
            let image = adopted.server.waitingForPiAuthorizations[imageKey]
            let collision = adopted.server.waitingForPi[otherAgent]?.first
            return (waiting, exact?.fingerprint, exact != nil, changed?.fingerprint, image?.fingerprint, collision)
        }
        #expect(adoptedState.0.map(\.entry.text) == ["remote", "changed after its remote authorization", "remote image", "local"])
        #expect(adoptedState.1 == nil && !adoptedState.2, "the exact marker cannot transfer the remote grant")
        #expect(adoptedState.3 == nil, "a changed payload cannot inherit its old remote grant")
        #expect(adoptedState.4 == nil, "changed image bytes cannot inherit the old payload grant")
        #expect(adoptedState.0[0].reviewFingerprint == remoteFingerprint, "an exact accepted remote payload becomes locally reviewable")
        #expect(adoptedState.0[1].reviewFingerprint != nil, "the mismatched payload remains locally reviewable")
        #expect(adoptedState.0[2].reviewFingerprint != nil, "changed image bytes remain locally reviewable")
        #expect(adoptedState.0[3].reviewFingerprint == nil, "known local provenance remains local")
        #expect(adoptedState.5?.entry.text == "local in another thread" && adoptedState.5?.reviewFingerprint == nil,
                "a matching operation id in another thread does not inherit the remote marker")
    }

    @Test func acceptedRemoteSendWithoutTransferableAuthoritySurvivesBindForOneLocalRetry() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let space = Fixture.space(path: old.dir.path)
                let saved = Fixture.agent(in: space)
                try await old.seed(Fixture.workspace([saved], space: space))

                let operation = UUID()
                let request = NativeThreadRequest.send(expectedSessionID: "before-start", generation: "old",
                    operationID: operation, text: "accepted remote message", delivery: .followUp)
                let item = try #require(RPCThreadState.heldItem(for: request, alone: false))
                let accepted = await old.server.enqueueValue {
                    old.server.holdBeforePi(item, for: saved.agent.id, transportAuthorization: { true }, remoteHeld: true)
                }
                #expect(accepted == .accepted(operationID: operation))
                let marker = await old.server.enqueueValue {
                    old.server.heldForHandoff.remoteHeldByThread?.first {
                        $0.agentID == saved.agent.id && $0.operationID == operation
                    }
                }
                #expect(marker?.fingerprint == RPCThreadState.heldSendFingerprint(item), "handoff carries the exact matching marker")

                let adopted = try await HostHandoffTests.handOver(old)
                defer { adopted.stop() }
                let pending = await adopted.server.enqueueValue {
                    (adopted.server.waitingForPi[saved.agent.id] ?? [],
                     adopted.server.waitingForPiAuthorizations[SessionServer.WaitingForPiSendKey(
                        agentID: saved.agent.id, operationID: operation)] != nil)
                }
                #expect(pending.0.count == 1 && pending.0[0].reviewFingerprint != nil,
                        "the accepted row survives handoff as local review")
                #expect(!pending.1, "no remote grant closure is installed on the new host")

                let log = adopted.dir.appendingPathComponent("stdin-remote-review.log")
                let session = try await adopted.server.createSession(params: CreateSessionParams(
                    cwd: space.path, command: StubPi.command,
                    env: ["SHEPHERD_AGENT_ID": saved.agent.id.rawValue, "STUB_PI_LOG": log.path], runtime: .rpc))
                try await adopted.server.updatePaneSession(tabID: saved.agent.tabID,
                    paneID: try #require(saved.agent.paneID), sessionID: session.id)
                let pi = PiAgent(host: adopted, agent: saved.agent, sessionID: session.id, log: log)
                let review = try await pi.snapshot("the adopted remote send to bind as a review row") {
                    $0.queue?.items.contains { $0.id == operation && $0.localReviewToken != nil } == true
                }
                #expect(pi.stdin("prompt").isEmpty, "binding and serving do not auto-send the uncertain remote message")
                let token = try #require(review.queue?.items.first { $0.id == operation }?.localReviewToken)
                let retryOperation = UUID()
                let first = try await pi.queue(.retryReviewed(id: operation, token: token), operationID: retryOperation, from: review)
                let replay = try await pi.queue(.retryReviewed(id: operation, token: token), operationID: retryOperation, from: review)
                #expect(first == .accepted(operationID: retryOperation) && replay == first)
                let delivered = try await pi.waitForStdin("prompt")
                #expect(delivered["message"] as? String == "accepted remote message")
                #expect(pi.stdin("prompt").count == 1, "one explicit local Retry delivers once")
            }
        }
    }

    @Test func waitingForPiAuthorityAndOperationIdentityAreThreadScoped() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let remote = try await PiAgent.launch(on: host)
        let local = try await PiAgent.launch(on: host)
        _ = try await remote.ready()
        _ = try await local.ready()

        let sharedID = UUID()
        func item(_ agent: PiAgent, _ text: String, alone: Bool = false) throws -> RPCThreadState.QueueItem {
            let request = NativeThreadRequest.send(expectedSessionID: agent.sessionID.rawValue, generation: "before-start",
                operationID: sharedID, text: text, delivery: .followUp)
            return try #require(RPCThreadState.heldItem(for: request, alone: alone))
        }
        let remoteItem = try item(remote, "remote held content")
        let duplicate = try item(remote, "remote held content")
        let olderClientRetry = try item(remote, "remote held content", alone: true)
        let conflict = try item(remote, "changed remote content")
        let localItem = try item(local, "local held content")
        let grant = Locked(true)
        let results = await host.server.enqueueValue {
            let first = host.server.holdBeforePi(remoteItem, for: remote.agent.id,
                                                  transportAuthorization: { grant.current }, remoteHeld: true)
            let replay = host.server.holdBeforePi(duplicate, for: remote.agent.id,
                                                   transportAuthorization: { grant.current }, remoteHeld: true)
            let olderRetry = host.server.holdBeforePi(olderClientRetry, for: remote.agent.id,
                                                       transportAuthorization: { grant.current }, remoteHeld: true)
            let conflict = host.server.holdBeforePi(conflict, for: remote.agent.id,
                                                     transportAuthorization: { grant.current }, remoteHeld: true)
            let secondThread = host.server.holdBeforePi(localItem, for: local.agent.id,
                                                         transportAuthorization: { false }, remoteHeld: false)
            return [first, replay, olderRetry, conflict, secondThread]
        }
        #expect(results[0] == .accepted(operationID: sharedID))
        #expect(results[1] == .accepted(operationID: sharedID), "same thread and payload is an idempotent retry")
        #expect(results[2] == .accepted(operationID: sharedID), "client capability changes preserve the same payload retry")
        #expect(results[3] == .failure(code: "operation_conflict", message: "Operation ID was reused with a different payload."))
        #expect(results[4] == .accepted(operationID: sharedID), "another thread owns an independent operation")

        grant.withValue { $0 = false }
        await host.server.enqueueValue {
            let waitingRemote = host.server.waitingForPi.removeValue(forKey: remote.agent.id)?.first
            let waitingLocal = host.server.waitingForPi.removeValue(forKey: local.agent.id)?.first
            if let waitingRemote, let thread = host.server.rpcThread(forAgent: remote.agent.id) {
                host.server.bindHeldSend(waitingRemote, agentID: remote.agent.id, to: thread)
            }
            if let waitingLocal, let thread = host.server.rpcThread(forAgent: local.agent.id) {
                host.server.bindHeldSend(waitingLocal, agentID: local.agent.id, to: thread)
            }
        }
        _ = try await local.waitForStdin("prompt")
        try await eventually("revoked remote send stays out") { remote.stdin("prompt").isEmpty }
        #expect(local.stdin("prompt").count == 1)
        #expect(local.stdin("prompt").first?["message"] as? String == "local held content")
    }

    /// A hand-off with no sender marker cannot prove who queued these messages. Even after a
    /// generic Retry, startup, a model change, new input and remote queue actions, only a local
    /// Send now of the reviewed text and attachments may deliver them.
    @Test func legacyHeldMessagesStayVisibleUntilExplicitLocalRetry() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let old = try ScratchServer.fresh()
                let space = Fixture.space(path: old.dir.path)
                let saved = Fixture.agent(in: space)
                try await old.seed(Fixture.workspace([saved], space: space))

                let firstID = UUID(), secondID = UUID()
                let firstText = "legacy first message"
                let secondText = "legacy second message"
                let png = NativeImage(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]), name: "kept.png")
                let first = NativeThreadRequest.send(expectedSessionID: saved.agent.effectivePiSessionID, generation: "preview",
                                                     operationID: firstID, text: firstText, delivery: .followUp, images: [png])
                let second = NativeThreadRequest.send(expectedSessionID: saved.agent.effectivePiSessionID, generation: "preview",
                                                      operationID: secondID, text: secondText, delivery: .followUp)
                #expect(try await old.server.nativeThread(agentID: saved.agent.id, request: first) == .accepted(operationID: firstID))
                #expect(try await old.server.nativeThread(agentID: saved.agent.id, request: second) == .accepted(operationID: secondID))

                let stripSenderMarkers: (inout [String: Any]) -> Void = { raw in
                    guard var held = raw["held"] as? [String: Any] else { return }
                    held.removeValue(forKey: "remoteHeld")
                    held.removeValue(forKey: "remoteHeldByThread")
                    raw["held"] = held
                }
                let adopted = try await HostHandoffTests.handOver(old, editRaw: stripSenderMarkers)
                let legacyItems = await adopted.server.enqueueValue { adopted.server.waitingForPi[saved.agent.id] ?? [] }
                #expect(legacyItems.map(\.entry.text) == [firstText, secondText])
                #expect(legacyItems.allSatisfy { $0.reviewFingerprint != nil })

                // A second hand-off keeps the already-established local review state.
                let repeated = try await HostHandoffTests.handOver(adopted)
                defer { repeated.stop() }
                let repeatedItems = await repeated.server.enqueueValue { repeated.server.waitingForPi[saved.agent.id] ?? [] }
                #expect(repeatedItems.map(\.entry.text) == [firstText, secondText])
                #expect(repeatedItems.allSatisfy { $0.reviewFingerprint != nil })

                let gate = "release-legacy-review"
                let log = repeated.dir.appendingPathComponent("stdin-legacy-review.log")
                let session = try await repeated.server.createSession(params: CreateSessionParams(
                    cwd: space.path, command: StubPi.command,
                    env: ["SHEPHERD_AGENT_ID": saved.agent.id.rawValue,
                          "STUB_PI_LOG": log.path, "STUB_PI_STARTUP_GATE": gate], runtime: .rpc))
                try await repeated.server.updatePaneSession(tabID: saved.agent.tabID,
                                                            paneID: try #require(saved.agent.paneID), sessionID: session.id)

                // Stop before serving, then run the ordinary start Retry. The prompt must remain
                // local review state, never become opening input that pi submits automatically.
                await repeated.server.stopKeepingAgent(sessionID: session.id)
                try await eventually("the held startup to stop") { await repeated.server.sessionInfo(sessionID: session.id)?.isAlive == false }
                let stopped = await repeated.server.enqueueValue { repeated.server.heldForHandoff.kept.first { $0.session == session.id } }
                #expect(stopped?.agentID == saved.agent.id)
                #expect(stopped?.openingPrompts.map(\.entry.id) == [firstID, secondID])
                #expect(stopped?.openingPrompts.allSatisfy { $0.reviewFingerprint != nil } == true)
                await repeated.server.retryStart(sessionID: session.id)

                let retryLog = repeated.dir.appendingPathComponent("stdin-legacy-review-retry.log")
                let retrySession = try await repeated.server.createSession(params: CreateSessionParams(
                    cwd: space.path, command: StubPi.command,
                    env: ["SHEPHERD_AGENT_ID": saved.agent.id.rawValue,
                          "STUB_PI_LOG": retryLog.path, "STUB_PI_STARTUP_GATE": gate], runtime: .rpc))
                let beforeRebind = await repeated.server.enqueueValue {
                    let leaf = repeated.server.state.tabs.first { $0.id == saved.agent.tabID }?.layout.leaf(withID: saved.agent.paneID ?? PaneID())
                    let kept = repeated.server.heldForHandoff.kept.first { $0.session == session.id }
                    return (leaf?.sessionID, kept?.openingPrompts.map(\.entry.id) ?? [], repeated.server.agentID(forSession: session.id))
                }
                #expect(beforeRebind.0 == session.id, "the pane still names the stopped session before Retry binds")
                #expect(beforeRebind.1 == [firstID, secondID], "Retry still has both unread prompts")
                #expect(beforeRebind.2 == saved.agent.id, "the kept session still resolves to its pane owner")
                try await repeated.server.updatePaneSession(tabID: saved.agent.tabID,
                                                            paneID: try #require(saved.agent.paneID), sessionID: retrySession.id)
                let retried = PiAgent(host: repeated, agent: saved.agent, sessionID: retrySession.id, log: retryLog)
                let rebindState = await repeated.server.enqueueValue {
                    let leaf = repeated.server.state.tabs.first { $0.id == saved.agent.tabID }?.layout.leaf(withID: saved.agent.paneID ?? PaneID())
                    return (leaf?.sessionID, repeated.server.heldForHandoff.kept.map(\.session),
                            repeated.server.waitingForPi[saved.agent.id]?.map(\.entry.id) ?? [],
                            repeated.server.waitingForPiAuthorizations.keys.map(\.operationID))
                }
                #expect(rebindState.0 == retrySession.id, "the retry session is bound to the owner pane")
                #expect(!rebindState.1.contains(session.id), "the stopped prompt was consumed by the retry bind")
                let queuedForRetry = await repeated.server.enqueueValue {
                    guard let thread = repeated.server.rpcThread(forAgent: saved.agent.id) else {
                        return (false, false, [String](), [String]())
                    }
                    return (true, thread.isServable, thread.unreadOpeningPrompts.map(\.entry.text), thread.items.map(\.entry.text))
                }
                #expect(queuedForRetry.2 == [firstText, secondText] || queuedForRetry.3 == [firstText, secondText],
                        "the retry thread retained its held prompt rows: \(queuedForRetry), binding: \(rebindState)")
                FileManager.default.createFile(atPath: repeated.dir.appendingPathComponent(gate).path, contents: nil)
                var snapshot = try await retried.snapshot("the legacy rows to reach local review") {
                    !$0.piSessionID.isEmpty && $0.queue?.items.count == 2
                }
                #expect(snapshot.queue?.items.map(\.text) == [firstText, secondText])
                #expect(snapshot.queue?.items.first?.images.map(\.name) == ["kept.png"])
                #expect(snapshot.queue?.paused == true)
                #expect(snapshot.queue?.notice?.contains("needs review on this Mac") == true)
                #expect(retried.stdin("prompt").isEmpty, "startup Retry did not submit either held message")
                let initialReviewToken = try #require(snapshot.queue?.items.first?.localReviewToken)

                // Neither a model change nor automatic queue recovery submits an ambiguous item.
                let modelOperation = UUID()
                #expect(try await retried.request(.setModel(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
                                                             operationID: modelOperation, model: "anthropic/claude-haiku"))
                        == .accepted(operationID: modelOperation))
                await repeated.server.enqueueValue { repeated.server.rpcThread(forAgent: saved.agent.id)?.drainIfReady() }
                #expect(retried.stdin("prompt").isEmpty)

                // New input may run on its own while the legacy queue remains paused.
                _ = try await retried.send("fresh local input", from: snapshot)
                let fresh = try await retried.waitForStdin("prompt")
                #expect(fresh["message"] as? String == "fresh local input")
                snapshot = try await retried.snapshot("the new input to settle") { !$0.running && $0.queue?.items.count == 2 }

                let tokenURL = repeated.dir.appendingPathComponent("remote-review-token")
                let port = try repeated.server.startRemoteListener(port: 0, tokenURL: tokenURL)
                let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                let remote = RemoteHostClient()
                defer { remote.disconnect() }
                _ = try await remote.connect(host: "127.0.0.1", port: port, token: token, clientName: "review-test",
                                             capabilities: RemoteProtocol.clientCapabilities)
                let remoteRetry = try await remote.nativeThread(agentID: saved.agent.id, request: .queue(
                    expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(),
                    action: .sendNow(ids: [firstID])))
                #expect(remoteRetry.failureCode == "local_review_required")
                let remoteDelete = try await remote.nativeThread(agentID: saved.agent.id, request: .queue(
                    expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(),
                    action: .delete(id: firstID)))
                #expect(remoteDelete.failureCode == "local_review_required")

                // A changed row is stale and cannot be retried. Restore the exact reviewed text
                // locally, then retry it once; replaying that operation ID cannot send it twice.
                let forbidden: [NativeQueueAction] = [.edit(id: firstID, text: "changed remotely"),
                    .hold(id: firstID, held: true), .move(id: firstID, index: 1), .clear]
                for action in forbidden {
                    let result = try await remote.nativeThread(agentID: saved.agent.id, request: .queue(
                        expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), action: action))
                    #expect(result.failureCode == "local_review_required")
                }
                #expect(try await retried.queue(.edit(id: firstID, text: "changed locally"), from: snapshot).failureCode == nil)
                snapshot = try await retried.snapshot("the changed legacy queue row") { $0.queue?.items.first?.text == "changed locally" }
                let stale = try await retried.queue(.retryReviewed(id: firstID, token: initialReviewToken), from: snapshot)
                #expect(stale.failureCode == "review_stale")
                snapshot = try await retried.snapshot()
                #expect(try await retried.queue(.edit(id: firstID, text: firstText), from: snapshot).failureCode == nil)
                snapshot = try await retried.snapshot("the reviewed text to be restored") { $0.queue?.items.first?.text == firstText }
                let exactReviewToken = try #require(snapshot.queue?.items.first?.localReviewToken)
                let inspectedImageID = NativeThreadImages.localReviewID(operation: firstID, token: exactReviewToken, index: 0)
                guard case .imageChunk(let inspectedImage) = try await retried.request(.image(
                    expectedSessionID: snapshot.piSessionID, imageID: inspectedImageID, offset: 0)) else {
                    Issue.record("The owning Mac could not inspect the handed-off attachment")
                    return
                }
                #expect(inspectedImage.data == png.data)
                let retryOperation = UUID()
                let localRetry = try await retried.queue(.retryReviewed(id: firstID, token: exactReviewToken),
                                                         operationID: retryOperation, from: snapshot)
                #expect(localRetry == .accepted(operationID: retryOperation))
                #expect(try await retried.queue(.retryReviewed(id: firstID, token: exactReviewToken),
                                                 operationID: retryOperation, from: snapshot)
                        == .accepted(operationID: retryOperation))
                let firstPrompt = try await retried.waitForStdin("prompt", count: 2)
                #expect(firstPrompt["message"] as? String == firstText)
                #expect((firstPrompt["images"] as? [[String: Any]])?.first?["data"] as? String == png.data.base64EncodedString())
                #expect(retried.stdin("prompt").count == 2, "the explicit local Retry went once")

                snapshot = try await retried.snapshot("the first legacy item to leave the queue and settle") {
                    !$0.running && $0.queue?.items.map(\.text) == [secondText]
                }
                #expect(snapshot.queue?.paused == true)
                let secondToken = try #require(snapshot.queue?.items.first { $0.id == secondID }?.localReviewToken)
                let secondRetry = try await retried.queue(.retryReviewed(id: secondID, token: secondToken), from: snapshot)
                #expect(secondRetry.failureCode == nil)
                let secondPrompt: [String: Any]
                do {
                    secondPrompt = try await retried.waitForStdin("prompt", count: 3)
                } catch {
                    let state = await repeated.server.enqueueValue {
                        guard let thread = repeated.server.rpcThread(forAgent: saved.agent.id) else { return "thread missing" }
                        return "items=\(thread.items.map { ($0.entry.text, $0.reviewFingerprint != nil, $0.entry.state) }); "
                            + "dispatches=\(thread.dispatches.map { ($0.text, $0.items.map { $0.entry.text }) }); "
                            + "running=\(thread.running), busy=\(thread.piBusy), paused=\(thread.paused), "
                            + "settle=\(thread.settleCapture != nil), afterCapture=\(thread.sendAfterCapture ?? [])"
                    }
                    Issue.record("second local Retry state after stdin timeout: \(state)")
                    throw error
                }
                #expect(secondPrompt["message"] as? String == secondText)
                #expect(retried.stdin("prompt").count == 3, "the items retained their order and each was submitted once")
            }
        }
    }

    /// A deleted design is held in memory for Undo, so the host waits out that window instead of completing the deletion.
    @Test func aDeletedDesignHoldsTheUpdateBackUntilUndoCloses() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        host.server.designUndoWindow = 2
        let design = Design(name: "Checkout funnel", createdAt: 1_000)
        _ = try await host.server.createDesign(design)
        func blocker() async -> String? { await host.server.enqueueValue { host.server.handoffBlocker } }

        _ = try await host.server.deleteDesign(design.id)
        #expect(await blocker() == "keeping a deleted design for Undo")
        try await host.server.undoDesignDeletion(design.id)
        try await eventually("nothing to wait for after Undo") { await blocker() == nil }

        _ = try await host.server.deleteDesign(design.id)
        #expect(await blocker() == "keeping a deleted design for Undo")
        try await eventually("the window to close") { await blocker() == nil }
    }

    /// Only a build that says it can take over is handed anything: an older one would start afresh beside the agents.
    @Test func onlyABuildThatTakesOverIsHandedTheWork() throws {
        let dir = try makeScratchDirectory("handoff-bundle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let contents = dir.appendingPathComponent("Shepherd.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        func info(_ values: [String: Any]) { (values as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"), atomically: true) }
        let bundle = dir.appendingPathComponent("Shepherd.app")
        #expect(!HostHandoff.accepts(bundle))
        info(["CFBundleVersion": "1"])
        #expect(!HostHandoff.accepts(bundle))
        info([HostHandoff.acceptsKey: HostHandoff.version])
        #expect(HostHandoff.accepts(bundle))
        info([HostHandoff.acceptsKey: HostHandoff.version + 1])
        #expect(!HostHandoff.accepts(bundle))
    }

    /// A staged pick crosses an update with the hold it reviewed: the reviewed Retry still
    /// authorizes and sends once on the picked harness. A build that hands over less still
    /// runs the choice the agent record carries, with the pre-update identity stale.
    @Test func aStagedPickAndItsHoldCrossAnUpdate() async throws {
        // In processes of their own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                try await HostHandoffTests.stagedPickCrosses(editing: { _ in }, oldBuild: false)
            }
        }
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                try await HostHandoffTests.stagedPickCrosses(editing: {
                    $0.held.stagedPicks = nil
                    for index in $0.held.kept.indices { $0.held.kept[index].revision = nil }
                }, oldBuild: true)
            }
        }
    }

    @MainActor
    private static func stagedPickCrosses(editing edit: @Sendable (inout HostHandoff) -> Void, oldBuild: Bool) async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("handoff-staged")
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let old = try ScratchServer(dir: dir, pi: setup)
        let log = dir.appendingPathComponent("input.log")
        old.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#])]
        old.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: dir.path)
        try await old.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await old.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        try await eventuallyOnMain("can't start") { old.server.state.agents.first { $0.id == id }?.startPhase == .cantStart }
        guard case .snapshot(let failed) = try await old.server.nativeThread(agentID: id, request: .snapshot()),
              let held = failed.startProblem?.heldOpening else {
            Issue.record("no held opening before the update"); return
        }
        let staged = try await old.server.nativeThread(agentID: id, request: .setModel(expectedSessionID: "",
            generation: "", operationID: UUID(), model: "kestrel:fixture/fixture"))
        guard case .accepted = staged else { Issue.record("pick not staged: \(staged)"); return }

        let next = try await HostHandoffTests.handOver(old, configure: { server in
            server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
                "STUB_PI_LOG": log.path,
                // Retry admits only the model and thinking level reviewed before handoff.
                "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#, "STUB_PI_REPORTED_THINKING": "low"])]
            server.setHarnesses(["kestrel": true])
        }, edit: edit)
        defer { next.stop() }
        #expect(next.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        guard case .snapshot(let snapshot) = try await next.server.nativeThread(agentID: id, request: .snapshot()),
              let crossed = snapshot.startProblem?.heldOpening else {
            Issue.record("no held opening after the update"); return
        }
        #expect(crossed == held || oldBuild, "the hold keeps its identity across the update")
        let threads = ThreadHosting(defaults: {
            .init(model: nil, thinking: .low, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: {
            var retry = AgentLaunchSettings()
            retry.childEnvironment = ["STUB_PI_LOG": log.path]
            return retry
        }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        if oldBuild {
            do {
                try await next.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: threads)
                Issue.record("pre-update retry went without its revision")
            } catch let error as RemoteCreateAgentError {
                #expect(error.message.contains("stale"))
            }
        }
        try await next.server.perform(.restartPi(newConversation: false, retry: oldBuild ? nil : held), on: id, hosting: threads)
        try await eventuallyOnMain("started") { next.server.state.agents.first?.startPhase == nil }
        let agent = try #require(next.server.state.agents.first)
        #expect(agent.engine == .kestrel)
        let session = try #require(next.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: next, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }

    /// Operation answers cross an update too: replaying a superseded stage after one
    /// answers as it did instead of replacing the newer choice, which Retry then runs.
    @Test func aSupersededStageReplayedAfterAnUpdateCannotReplaceTheNewerChoice() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                try await HostHandoffTests.supersededReplayAfterHandoff()
            }
        }
    }

    @MainActor
    private static func supersededReplayAfterHandoff() async throws {
        try StubPi.installAsEngine()
        let dir = try makeScratchDirectory("handoff-replay")
        let setup = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
        let old = try ScratchServer(dir: dir, pi: setup)
        let log = dir.appendingPathComponent("input.log")
        old.server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
            "STUB_PI_LOG": log.path,
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#])]
        old.server.setHarnesses(["kestrel": true])
        let space = Space(name: "scratch", path: dir.path)
        try await old.server.addSpace(space)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_EXIT": "1", "STUB_PI_LOG": log.path]
        let config = NewAgentConfig(spaceID: space.id, workingDirectory: dir.path,
                                    model: "pi:stub/model-a", thinking: .low, initialPrompt: "tools:0 first")
        let receipt = try await old.server.startNewAgentWithReceipt(config, launch: launch, defaultServiceTier: .standard)
        let id = receipt.agentID
        try await eventuallyOnMain("can't start") { old.server.state.agents.first { $0.id == id }?.startPhase == .cantStart }
        guard case .snapshot(let failed) = try await old.server.nativeThread(agentID: id, request: .snapshot()),
              let held = failed.startProblem?.heldOpening else {
            Issue.record("no held opening before the update"); return
        }
        let first = UUID(), second = UUID()
        guard case .accepted = try await old.server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: "", generation: "", operationID: first, model: "stub/model-b")) else {
            Issue.record("first pick not staged"); return
        }
        guard case .accepted = try await old.server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: "", generation: "", operationID: second, model: "kestrel:fixture/fixture")) else {
            Issue.record("second pick not staged"); return
        }

        let next = try await HostHandoffTests.handOver(old, configure: { server in
            server.harnesses = [.kestrel: StubbedHarness(id: .kestrel, environment: [
                "STUB_PI_LOG": log.path,
                // Retry admits only the model and thinking level reviewed before handoff.
                "STUB_PI_MODEL": #"{"provider":"fixture","id":"fixture"}"#, "STUB_PI_REPORTED_THINKING": "low"])]
            server.setHarnesses(["kestrel": true])
        })
        defer { next.stop() }
        // The superseded operation replays its answer; the newer choice stands.
        let replayed = try await next.server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: "", generation: "", operationID: first, model: "stub/model-b"))
        guard case .accepted(let answered) = replayed, answered == first else {
            Issue.record("superseded replay answered differently: \(replayed)"); return
        }
        #expect(next.server.state.agents.first { $0.id == id }?.engine == .kestrel)
        #expect(next.server.state.agents.first { $0.id == id }?.model == "fixture/fixture")
        guard case .snapshot(let snapshot) = try await next.server.nativeThread(agentID: id, request: .snapshot()),
              let crossed = snapshot.startProblem?.heldOpening, crossed == held else {
            Issue.record("the hold changed across the update"); return
        }
        let threads = ThreadHosting(defaults: {
            .init(model: nil, thinking: .low, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: {
            var retry = AgentLaunchSettings()
            retry.childEnvironment = ["STUB_PI_LOG": log.path]
            return retry
        }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        try await next.server.perform(.restartPi(newConversation: false, retry: held), on: id, hosting: threads)
        try await eventuallyOnMain("started") { next.server.state.agents.first?.startPhase == nil }
        let agent = try #require(next.server.state.agents.first)
        let session = try #require(next.server.state.tabs.first?.layout.leaves.first?.sessionID)
        let pi = PiAgent(host: next, agent: agent, sessionID: session, log: log)
        try await eventuallyOnMain("the held message") {
            pi.stdin("prompt").contains { $0["message"] as? String == "tools:0 first" }
        }
        #expect(pi.stdin("prompt").filter { $0["message"] as? String == "tools:0 first" }.count == 1)
    }
}
