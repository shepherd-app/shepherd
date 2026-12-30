import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The host runs a Muse Code thread's Notification hooks from the events its adapter emits.
@Suite("Muse Code notification hooks", .integrationTimeLimit)
struct MuseHookTests {
    @Test func failuresSignInsAndMusesOwnQuestionsNotify() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command", "command": "cat >> heard; echo >> heard"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "muse-hooks")
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        func failed(_ message: String) -> RPCEvent {
            .agentEnd(messages: [RPCMessage(role: "assistant", content: [], stopReason: "error", errorMessage: message)], willRetry: false)
        }
        queue.sync {
            features.observe(failed("Muse Code could not finish the turn."))
            features.observe(failed("Sign in to Muse Code in Shepherd, then retry."))
            features.observe(.extensionUIRequest(RPCExtensionUIRequest(id: "a", method: "select", title: "Muse Code: shell")))
        }
        try await eventually("all three notifications") {
            let heard = (try? String(contentsOf: space.appendingPathComponent("heard"), encoding: .utf8)) ?? ""
            return ["failed", "signed_out", "question"].allSatisfy { heard.contains("\"\($0)\"") }
        }
    }

    @Test func whatAHookSaysAtAQuestionWaitsForTheNextPrompt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command",
            "command": #"echo '{"additionalContext":"look up"}'"#]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "muse-hooks-context")
        // Stands in for the adapter: keeps what the host sends it.
        let session = try RPCSession(params: CreateSessionParams(cwd: space.path, command: ["/bin/sh", "-c", "exec cat > sent"], runtime: .rpc),
                                     queue: queue)
        defer { queue.sync { session.shutdown() } }
        session.start()
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        queue.sync {
            features.session = session
            features.observe(.extensionUIRequest(RPCExtensionUIRequest(id: "a", method: "select", title: "Muse Code: shell")))
        }
        try await eventually("the hook's context") {
            let sent = (try? String(contentsOf: space.appendingPathComponent("sent"), encoding: .utf8)) ?? ""
            return sent.split(separator: "\n").contains { $0.contains("look up") && $0.contains(#""deliverAs":"context""#) }
        }
    }
}

/// Real Muse adapter and --tool-hook, with only the MSP service replaced. The stub launches the
/// configured PreToolUse once per session open. It records no inputs or credentials.
private struct HookMuse: AgentHarness {
    private final class Marker {}
    let id = AgentEngine.muse
    let name = "Muse Code"
    let note = "fixture"
    let home: URL
    let executable: URL

    init(root: URL) throws {
        home = root.appendingPathComponent("muse")
        executable = root.appendingPathComponent("adapter")
        let built = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("shepherd-codex-adapter")
        try FileManager.default.copyItem(at: built, to: executable)
        let helpers = root.appendingPathComponent("harnesses/muse/versions/1.0.0-R100.1/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: root.appendingPathComponent("harnesses/muse/current.json"))
        let binary = helpers.appendingPathComponent("muse")
        try #"""
        #!/usr/bin/python3 -I
        import json, os, subprocess, sys
        hooks = json.loads(next(a[6:] for a in sys.argv if a.startswith("hooks=")))
        for line in sys.stdin:
            frame = json.loads(line)
            if "id" not in frame: continue
            method = frame["method"]
            result = {}
            if method == "initialize":
                result = {"schema":{"version":1}, "sessionDurability":"durable", "grantedCapabilities":["sessionMcp"]}
            if method in ("session/start", "session/resume"):
                result = {"session":{"sessionId":"fixture", "modelId":"spark"}}
            if method == "session/setApprovalMode":
                result = {"effectiveMode":frame["params"]["mode"]}
            print(json.dumps({"jsonrpc":"2.0", "id":frame["id"], "result":result}), flush=True)
            if method in ("session/start", "session/resume"):
                payload = {"hook_event_name":"PreToolUse", "tool_name":"bash", "tool_input":{"command":"true"}, "tool_use_id":"fixture"}
                command = hooks["PreToolUse"][0]["hooks"][0]["command"]
                ran = subprocess.run(command, shell=True, input=json.dumps(payload), capture_output=True, text=True, timeout=10)
                with open(os.path.join(os.environ["MUSE_HOME"], "heard"), "a") as log:
                    print(method, ran.returncode, file=log)
        """#.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }

    func runs(_ config: NewAgentConfig) -> Bool { true }
    func models() -> ModelListing { ModelListing(models: ["meta/spark"], defaultModel: "meta/spark") }
    func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
        var line = try MuseHarness(home: home).command(for: agent, cwd: cwd, launch: launch)
        line.argv[0] = executable.path
        return line
    }
    func install(on server: SessionServer) {
        server.harnesses[.muse] = self
        server.setHarnesses(["muse": true])
    }
    var heard: String { (try? String(contentsOf: home.appendingPathComponent("heard"), encoding: .utf8)) ?? "" }
}

extension MuseHookTests {
    @Test func aWatchedMuseThreadRefreshesItsHookAfterHandoff() async throws {
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported {
                let pi = try Fixture.isolatedHarnessHome()
                let muse = try HookMuse(root: pi.home.deletingLastPathComponent())
                let old = try ScratchServer(pi: pi)
                muse.install(on: old.server)
                let space = Space(name: "muse", path: old.dir.path)
                try await old.server.addSpace(space)
                var config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: "muse:meta/spark", thinking: .medium)
                config.nameIsFinal = true
                let id = try await old.server.startNewAgent(config, launch: AgentLaunchSettings(), defaultServiceTier: .standard)
                try await eventually("Muse's original hook") { muse.heard == "session/start 0\n" }
                let first = try #require(await old.server.enqueueValue { old.server.boundSession(of: id) })
                let retired = muse.executable.appendingPathExtension("old")
                try FileManager.default.moveItem(at: muse.executable, to: retired)
                try FileManager.default.copyItem(at: retired, to: muse.executable)
                try FileManager.default.removeItem(at: retired)
                let next = try await HostHandoffTests.handOver(old, configure: { muse.install(on: $0) })
                defer { next.stop() }
                let path = next.dir.appendingPathComponent("watch.sock").path
                try next.server.startLocalListener(path: path)
                let viewer = RemoteHostClient(localSocket: path)
                defer { viewer.disconnect() }
                _ = try await viewer.connect(host: "", port: 0, token: "", clientName: "Shepherd")
                try await viewer.subscribeNativeThreads([id])
                let refresh = Task { @MainActor in
                    await next.server.refreshAdoptedEngines(every: .milliseconds(50)) { agent in
                        AgentSpawn(agent: agent, cwd: space.path, settings: AgentLaunchSettings())
                    }
                }
                defer { refresh.cancel() }
                try await eventually("one Muse resume with a working hook", timeout: .seconds(20)) {
                    muse.heard == "session/start 0\nsession/resume 0\n"
                }
                let second = try #require(await next.server.enqueueValue { next.server.boundSession(of: id) })
                #expect(first != second)
            }
        }
    }
}
