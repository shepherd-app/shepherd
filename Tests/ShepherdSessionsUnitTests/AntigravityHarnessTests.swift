import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Antigravity harness")
struct AntigravityHarnessTests {
    private static let ready = AntigravityInstallation.Status.ready(version: "1.6.2", binary: URL(fileURLWithPath: "/fixture/bin/agy"))

    private func make(_ found: AntigravityInstallation.Status?, home: URL = URL(fileURLWithPath: "/fixture/antigravity")) -> AntigravityHarness {
        AntigravityHarness(home: home, discovery: AntigravityDiscovery(found: found))
    }

    @Test func theVersionIsReadFromTheFirstLineAndComparedAsNumbers() {
        #expect(AntigravityInstallation.version(in: "1.4.8\n") == "1.4.8")
        #expect(AntigravityInstallation.version(in: "agy version 1.6.2 (build 9)\n1.0.0\n") == "1.6.2")
        #expect(AntigravityInstallation.version(in: "v1.10.0") == "1.10.0")
        for output in ["", "agy", "1.6", "error\n1.6.2"] { #expect(AntigravityInstallation.version(in: output) == nil, "\(output)") }
        #expect(!AntigravityInstallation.isSupported("1.4.8"))
        #expect(!AntigravityInstallation.isSupported("1.6.0"))
        #expect(AntigravityInstallation.isSupported("1.6.1"))
        #expect(AntigravityInstallation.isSupported("1.10.0"))
        #expect(AntigravityInstallation.isSupported("2.0.0"))
    }

    @Test func itIsOffUntilInstalledAndSwitchedOnAndNeedsAUsableAgy() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/antigravity-offer")
        let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: nowhere), home: nowhere))
        _ = offer.set(["antigravity": true])
        #expect(offer.runtimeStore(for: .antigravity) != nil && offer.antigravity.snapshot == .missing)
        #expect(!offer.isOn(.antigravity), "a switch turned on before the install starts nothing")
        _ = offer.set([:])
        offer.antigravity = AntigravityDiscovery(found: Self.ready)
        #expect(!offer.isOn(.antigravity))
        _ = offer.set(["antigravity": true])
        #expect(offer.isOn(.antigravity))
        for found in [nil, .missing, .unsigned, .unreadable, .tooOld(version: "1.4.8")] as [AntigravityInstallation.Status?] {
            offer.antigravity = AntigravityDiscovery(found: found)
            #expect(!offer.isOn(.antigravity))
        }
    }

    @Test func itsRowSaysWhatWasFound() throws {
        let cases: [(AntigravityInstallation.Status?, String, Bool?)] = [
            (nil, "Checking", nil),
            (.missing, "Not installed", false),
            (.tooOld(version: "1.4.8"), "1.4.8, needs 1.6.1", false),
            (.unsigned, "Not signed by Google", false),
            (.unreadable, "Couldn’t read its version", false),
            (Self.ready, "1.6.2", true),
        ]
        for (found, note, installed) in cases {
            let row = try #require(AgentHarnesses.rows([make(found)], switched: ["antigravity": true]).last)
            #expect(row == HostSettings.Harness(id: "antigravity", name: "Antigravity", note: note, on: installed == true,
                                                installed: installed))
        }
        let old = Data(#"{"id":"antigravity","name":"Antigravity","note":"1.6.2","on":true}"#.utf8)
        #expect(try JSONDecoder().decode(HostSettings.Harness.self, from: old).installed == nil)
    }

    @Test func aMoveToItCarriesNoGoalAndNoTurnHeldPartWay() {
        let harness: any AgentHarness = make(Self.ready)
        #expect(!harness.keepsGoals && !harness.continuesInterruptedTurns)
    }

    @Test func aModelNeedsGooglesPrefixASafeIdAndAUsableAgy() throws {
        let harness = make(Self.ready)
        try harness.check(model: "google/gemini-fixture-3.1")
        for model in ["google/", "meta/x", "gemini", "google/../x", "google/a b", "google/é", "google/" + String(repeating: "a", count: 257)] {
            #expect(throws: AntigravityHarness.Problem.self, "\(model)") { try harness.check(model: model) }
        }
        let old = #expect(throws: AntigravityHarness.Problem.self) { try self.make(.tooOld(version: "1.4.8")).check(model: "google/a") }
        #expect(old?.description == "Antigravity 1.4.8 is too old. Update it to 1.6.1 or later.")
    }

    @Test func agyGetsNoKeysAndNoOtherVariables() {
        let env = AntigravityHarness.environment(inherited: [
            "HOME": "/home/fixture", "PATH": "/inherited", "SHELL": "/bin/zsh", "GEMINI_API_KEY": "shell", "GOOGLE_API_KEY": "shell",
            "GOOGLE_APPLICATION_CREDENTIALS": "shell", "SHEPHERD_ANTIGRAVITY_FULL_ACCESS": "1", "SHEPHERD_SOCKET": "unrelated",
        ], loginPath: "/login/bin")
        #expect(env == ["HOME": "/home/fixture", "PATH": "/login/bin", "SHELL": "/bin/zsh", "AGY_CLI_DISABLE_AUTO_UPDATE": "true"])
        #expect(AntigravityHarness.environment(inherited: ["PATH": "/inherited"], loginPath: nil)["PATH"] == "/inherited")
    }

    @Test func onlyFullAccessGetsThePersonsSSHAgent() throws {
        let home = try makeScratchDirectory("agy-connections")
        let proxies = Dictionary(uniqueKeysWithValues: HarnessConnections.proxies.map { ($0, "http://\($0).fixture") })
        func connections(_ agent: Agent, _ shell: [String: String]) throws -> [String: String] {
            let harness = AntigravityHarness(home: home, discovery: AntigravityDiscovery(found: Self.ready, connections: shell))
            let launch = AgentHarnessLaunch(model: "google/gemini-fixture", thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                            instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
            let env = try harness.command(for: agent, cwd: "/fixture", launch: launch).env
            // What the adapter passes on is what it was given, and a socket added on the way stops there.
            let offered = env.merging(shell) { $1 }
            let child = try AntigravityConfiguration(environment: env, cwd: "/fixture").childEnvironment(offered)
            let names = HarnessConnections.names(fullAccess: true)
            #expect(child.filter { names.contains($0.key) } == env.filter { names.contains($0.key) })
            return child.filter { names.contains($0.key) }
        }
        let shell = proxies.merging(["SSH_AUTH_SOCK": "/fixture/agent"]) { $1 }
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        #expect(try connections(agent, shell) == shell)
        #expect(try connections(agent, [:]) == [:], "absent stays absent")
        var started = agent
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: true)
        #expect(try connections(started, shell) == proxies)
    }

    @Test func aLookTakesTheLoginShellsProxiesAndSSHAgent() {
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: URL(fileURLWithPath: "/nonexistent/antigravity-offer")), loginPath: { nil })
        let host = ["PATH": "/usr/bin", "SSH_AUTH_SOCK": "/host/agent"]
        #expect(discovery.inherited(host) == host, "nothing has looked yet")
        let shell = ["SSH_AUTH_SOCK": "/login/agent", "HTTPS_PROXY": "http://login.fixture"]
        LoginShell.$suppliedEnvironment.withValue(shell) { _ = discovery.refresh() }
        #expect(discovery.inherited(host) == shell.merging(["PATH": "/usr/bin"]) { $1 })
    }

    @Test func onlyOrdinaryThreadsRunWithFullAccess() throws {
        // A start writes the thread's instructions under the harness's home.
        let home = try makeScratchDirectory("agy-command")
        let harness = make(Self.ready, home: home)
        func access(_ agent: Agent, _ tools: [String: String] = [:]) throws -> String? {
            var launch = AgentHarnessLaunch(model: "google/gemini-fixture", thinking: nil, userHome: "/fixture", socketPath: "/fixture/socket",
                                            instructionsDirectory: URL(fileURLWithPath: "/fixture/instructions"))
            // A parent's grant is never passed on.
            launch.toolEnvironment = tools.merging(["SHEPHERD_ANTIGRAVITY_FULL_ACCESS": "1"]) { $1 }
            let command = try harness.command(for: agent, cwd: "/fixture", launch: launch)
            #expect(command.argv.last == "--antigravity-rpc")
            #expect(command.env["SHEPHERD_ANTIGRAVITY_BINARY"] == "/fixture/bin/agy")
            #expect(command.env["SHEPHERD_ANTIGRAVITY_MODEL"] == "gemini-fixture")
            return command.env["SHEPHERD_ANTIGRAVITY_FULL_ACCESS"]
        }
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        #expect(try access(agent) == "1")
        #expect(try access(agent) == "1", "a resumed thread has the same access")
        for key in ["SHEPHERD_AUTOMATION", "SHEPHERD_LOOP_STEP"] { #expect(try access(agent, [key: "1"]) == nil) }
        let restricted: [(String, (inout Agent) -> Void)] = [
            ("a Project worker", { $0.projectWorkerFor = ProjectID() }),
            ("an execution", { $0.executionFor = ProjectExecutionKey(ownerID: UUID(), projectID: ProjectID(), operationID: UUID()) }),
            ("an automation", { $0.automationOrigin = AutomationOrigin(automationID: AutomationID()) }),
            ("started by a restricted thread", { $0.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: true) }),
            ("sent from another Mac", { $0.dispatchedFrom = DispatchedFrom(hostID: UUID(), hostName: "Studio", agentTitle: "Lead", dispatchID: UUID(), at: 1) }),
        ]
        var started = agent, design = agent
        started.startedBy = StartedBy(agentID: AgentID(), agentTitle: "Lead", at: 1, depth: 1, asksFirst: false)
        design.designID = DesignID()
        for full in [started, design] { #expect(try access(full) == "1") }
        for (kind, change) in restricted {
            var other = agent
            change(&other)
            #expect(try access(other) == nil, "\(kind)")
        }
        // These need more than asking first, so they don't start at all.
        let refused: [(inout Agent) -> Void] = [{ $0.sideChatOf = AgentID() }, { $0.coordinatorFor = ProjectID() }]
        for change in refused {
            var other = agent
            change(&other)
            let problem = #expect(throws: AntigravityHarness.Problem.self) { try access(other) }
            #expect(problem?.description == "Antigravity can't run this kind of thread yet.")
        }
    }
}
