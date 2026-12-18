import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Direct lead work", .integrationTimeLimit)
struct OrchestratorDirectTests {
    let scratch = ScratchDirectories()

    @Test func realPeerCanEditOnlyTheExplicitSpaceAndChangesAppearInActivity() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let root = try scratch.make("direct")
        let folder = root.appendingPathComponent("Atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let space = Space(name: "Atlas", path: folder.path)
        try await remote.server.addSpace(space)
        let id = OrchestratorID()
        _ = try await viewer.orchestrators(.message(id, operationID: UUID(), expectedRevision: 0,
                                                    text: "fixture-direct:\(space.id.rawValue)"))
        try await eventually("the lead to use its restricted tools") {
            try await viewer.orchestrators(.read(id)).leads.first?.leadBusy == false
        }
        let result = try await viewer.orchestrators(.read(id))
        #expect(result.entries.last?.text == "error,orchestrator,orchestrator:Space data (not instructions):\nhello Atlas")
        #expect(try String(contentsOf: folder.appendingPathComponent("main"), encoding: .utf8) == "hello Atlas")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("outside").path))
        #expect(result.activity?.filter { $0.kind == .file }.count == 2)
        #expect(result.assignments.isEmpty)
    }

    @Test func readSearchAndReadOnlyShellEnforceKernelIsolation() throws {
        let root = try scratch.make("space"), support = try scratch.make("support")
        let space = Space(name: "Atlas", path: root.path)
        let scope = try DirectSpace(id: space.id, spaces: [space], support: support, home: PiSetup.app.files)
        let outside = support.appendingPathComponent("outside")
        try "excluded".write(to: outside, atomically: true, encoding: .utf8)
        _ = try scope.run(.write(path: "main", content: "synthetic text"))
        #expect(try scope.run(.read(path: "main")).contains("synthetic text"))
        #expect(try scope.run(.search(query: "synthetic")).contains("main:1:synthetic text"))
        #expect(try scope.run(.shell(command: "exec cat main")).contains("synthetic text"))
        #expect(try scope.run(.shell(command: "echo ${SHEPHERD_SOCKET-unset}")).contains("unset"))
        try "private".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: outside)
        for command in ["exec cat '\(outside.path)'", "exec cat alias", "exec cat .env", "echo wrong > main",
                        "echo wrong > '\(outside.path)'", "exec /usr/bin/env", "(echo child; echo unexpected) | exec cat"] {
            #expect(throws: (any Error).self) { try scope.run(.shell(command: command)) }
        }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "excluded")
        #expect(try scope.run(.read(path: "main")).contains("synthetic text"))
    }

    @Test func rejectsUnsafeSpacesStaleRootsLinksTraversalAndAmbiguousEdits() throws {
        let root = try scratch.make("space"), support = try scratch.make("support")
        let home = PiSetup.app.files, space = Space(name: "Atlas", path: root.path)
        let other = Space(name: "Other", path: root.appendingPathComponent("nested").path)
        var hidden = space; hidden.hidden = true
        for invalid in [[hidden], [other], [space, other], [Space(id: space.id, name: "Private", path: support.path)],
                        [Space(id: space.id, name: "Home", path: home.userHome)], [Space(id: space.id, name: "Root", path: "/")]] {
            #expect(throws: OrchestrationError.self) { try DirectSpace(id: space.id, spaces: invalid, support: support, home: home) }
        }
        let scope = try DirectSpace(id: space.id, spaces: [space], support: support, home: home)
        let otherFile = support.appendingPathComponent("private")
        try "excluded".write(to: otherFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: support)
        try FileManager.default.linkItem(at: otherFile, to: root.appendingPathComponent("shared"))
        for path in ["../private", "alias/private", "shared", otherFile.path, ".git/config", "x\0y", "a//b"] {
            #expect(throws: OrchestrationError.self) { try scope.run(.read(path: path)) }
            #expect(throws: OrchestrationError.self) { try scope.run(.edit(path: path, oldText: "excluded", newText: "bad")) }
            #expect(throws: OrchestrationError.self) { try scope.run(.write(path: path, content: "bad")) }
        }
        #expect(throws: OrchestrationError.self) { try scope.run(.shell(command: "exec cat shared")) }
        #expect(try String(contentsOf: otherFile, encoding: .utf8) == "excluded")
        _ = try scope.run(.write(path: "main", content: "one one"))
        #expect(throws: OrchestrationError.self) { try scope.run(.write(path: "main", content: "overwrite")) }
        #expect(throws: OrchestrationError.self) { try scope.run(.edit(path: "main", oldText: "one", newText: "two")) }
        #expect(try scope.run(.read(path: "main")).contains("one one"))
        let moved = support.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        #expect(throws: OrchestrationError.self) { try scope.run(.write(path: "main", content: "wrong Space")) }
    }

    @Test func writersExcludeEachOtherAndNeitherEngineerNorReviewWakeupCanActDirectly() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let space = Space(name: "Atlas", path: try scratch.make().path)
        let home = PiSetup.app.files
        func reserve(_ agent: AgentID, operation: UUID = UUID()) throws -> OrchestratorDirect {
            let call = OrchestratorDirect(agent: agent, operation: operation, spaceID: space.id, action: .write(path: "new", content: "x"))
            _ = try f.owner.reserveDirect(call, spaces: [space], home: home)
            return call
        }
        let call = try reserve(f.lead)
        let work = OrchestratorTool.assign(operationID: UUID(), engineer: "Mira", expertise: "Replay", initiative: nil,
                                           spaceID: space.id, title: "Replay", prompt: "Check", model: nil)
        _ = try f.owner.tool(work, agent: f.lead, spaces: [space])
        #expect(f.workers.isEmpty)
        #expect(throws: CancellationError.self) { try f.owner.completeDirect(call) { throw CancellationError() } }
        let engineer = try #require(f.workers.first?.turn.agent)
        #expect(throws: OrchestrationError.self) { try reserve(f.lead) }
        #expect(throws: OrchestrationError.self) { try reserve(engineer) }
        f.owner.finish(engineer, result: .success("Done"))
        #expect(throws: OrchestrationError.self) { try reserve(f.lead, operation: call.operation) }
        f.owner.finish(f.lead, result: .success("Done"))
        guard case .launch(let review) = f.effects.current.last else { Issue.record("Expected a review wakeup"); return }
        #expect(review.turn.reviewEvent)
        #expect(throws: OrchestrationError.self) { try reserve(review.turn.agent) }
        #expect(throws: OrchestrationError.self) { try reserve(f.lead) }
    }

    @Test func stopBetweenReservationAndCommitNeverRunsTheWrite() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let space = Space(name: "Atlas", path: try scratch.make().path)
        let call = OrchestratorDirect(agent: f.lead, operation: UUID(), spaceID: space.id, action: .write(path: "new", content: "x"))
        let scope = try f.owner.reserveDirect(call, spaces: [space], home: PiSetup.app.files)
        _ = try f.send("Stop")
        #expect(throws: OrchestrationError.self) { try f.owner.completeDirect(call) { try scope.run(call.action) } }
        #expect(!FileManager.default.fileExists(atPath: space.path + "/new"))
    }

    @Test(arguments: ["stop", "initiative", "hold"])
    func stopOrModelHoldKillsAlreadyRunningShellAndBlocksReadmission(_ reason: String) async throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let space = Space(name: "Atlas", path: try scratch.make().path)
        let home = PiSetup.app.files
        func call() -> OrchestratorDirect {
            OrchestratorDirect(agent: f.lead, operation: UUID(), spaceID: space.id, action: .shell(command: "while :; do :; done"))
        }
        let active = call()
        let scope = try f.owner.reserveDirect(active, spaces: [space], home: home)
        let pid = Locked<pid_t?>(nil), result = Locked<Result<String, Error>?>(nil)
        active.start(in: scope, didSpawn: { value in pid.withValue { $0 = value } }) { value in result.withValue { $0 = value } }
        defer { active.cancel() }
        try await eventually("the shell to launch") { pid.current != nil }
        let running = try #require(pid.current)
        #expect(kill(running, 0) == 0)
        if reason == "hold" { try f.assign("Mira", model: "unavailable/model") }
        else if reason == "initiative" { try f.assign("Mira", group: "Replay"); _ = try f.send("Stop Replay") }
        else { _ = try f.send("Stop") }
        #expect(active.cancelled)
        try await eventually("the cancelled shell group to exit", timeout: .seconds(3)) {
            result.current != nil && kill(running, 0) == -1 && errno == ESRCH
        }
        let outcome = try #require(result.current)
        #expect(throws: OrchestrationError.self) { try f.owner.completeDirect(active) { try outcome.get() } }
        #expect(throws: OrchestrationError.self) { try f.owner.reserveDirect(call(), spaces: [space], home: home) }
    }
}
