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

    /// Freezes `old` (never stop it after) and starts the server that takes over from it.
    static func handOver(_ old: ScratchServer, configure: (SessionServer) -> Void = { _ in }) async throws -> ScratchServer {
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
        let next = try ScratchServer(dir: old.dir, adopting: try HostHandoff.read(written.current))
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
            let quiet = handed.first { $0.name == "Quiet" }, loud = handed.first { $0.name == "Loud" }
            return quiet != nil && quiet?.reader == nil && loud?.reader != nil
        }
        let apps = await old.snapshots()
        #expect(apps[quiet]?.status.isLive == true && apps[loud]?.status.isLive == true, "a hand-over that didn't happen changes nothing")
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
}
