import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

struct ClaudeHarnessTests {
    @Test func staleClaudeLookupsCannotPublishOverNewerAccountsOrCapabilities() async throws {
        var cache = ClaudeHarness.Listed()
        let first = cache.begin(key: "runtime", account: 0, now: .now)
        let second = cache.begin(key: "runtime", account: 0, now: .now)
        let stale = try #require(first)
        let current = try #require(second)
        let rows = [ClaudeAccount.Model(id: "new", effortLevels: ["low"])]
        let published = cache.publish(rows, key: "runtime", lookup: current)
        let late = cache.publish([], key: "runtime", lookup: stale)
        #expect(published && !late)
        #expect(cache.kept?.models == rows)
        cache.invalidate()
        let wrongAccount = cache.begin(key: "runtime", account: 0, now: .now)
        let invalidated = cache.publish(rows, key: "runtime", lookup: current)
        #expect(wrongAccount == nil && !invalidated)
        #expect(cache.kept == nil)
        let cancelled = await Task {
            var local = ClaudeHarness.Listed()
            let lookup = local.generation
            withUnsafeCurrentTask { $0?.cancel() }
            return local.publish(rows, key: "runtime", lookup: lookup)
        }.value
        #expect(!cancelled)
    }

    @Test func aNewerListingWinsOverAnExpiredCommandLookup() throws {
        let root = try makeScratchDirectory("claude-sequence")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fixture")
        let harness = ClaudeHarness(support: root)
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let launch = AgentHarnessLaunch(model: "anthropic/opus", thinking: nil, userHome: root.path,
                                        socketPath: "fixture", instructionsDirectory: root)
        func publish(_ models: [ClaudeAccount.Model], now: Date) throws {
            let account = ClaudeHarness.accountGeneration
            let lookup = try #require(ClaudeHarness.listed.withLock { $0.begin(key: executable.path, account: account, now: now) })
            #expect(ClaudeHarness.listed.withLock { $0.publish(models, key: executable.path, lookup: lookup) })
        }
        // Seed the cache, then read it expired: the command must refresh.
        try publish([.init(id: "opus", effortLevels: ["low"])], now: .now)
        let expired = Date().addingTimeInterval(601)
        // A newer listing wins while the refresh runs: the stale levels never reach the adapter.
        #expect(throws: LaunchInventory.Problem.checking) {
            try harness.command(for: agent, cwd: root.path, launch: launch, executable: executable,
                                environment: [:], now: expired) {
                try publish([.init(id: "opus", effortLevels: ["high"])], now: expired)
                return [.init(id: "opus", effortLevels: ["max"])]
            }
        }
        // A background download can also replace the rows under the same lookup.
        #expect(throws: LaunchInventory.Problem.checking) {
            try harness.command(for: agent, cwd: root.path, launch: launch, executable: executable,
                                environment: [:], now: expired) {
                try publish([.init(id: "opus", effortLevels: ["low"])], now: .now)
                return [.init(id: "opus", effortLevels: ["max"])]
            }
        }
        // An unchanged lookup still uses its refresh.
        let command = try harness.command(for: agent, cwd: root.path, launch: launch, executable: executable,
                                          environment: [:], now: expired) {
            [.init(id: "opus", effortLevels: ["max"])]
        }
        let index = try #require(command.argv.firstIndex(of: "--effort-levels"))
        #expect(command.argv[index + 1] == "max")
    }

    @Test func coldAndExpiredClaudeCommandsRefreshOnlyReportedEfforts() throws {
        let root = try makeScratchDirectory("claude-commands")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let launch = AgentHarnessLaunch(model: "anthropic/opus", thinking: nil, userHome: root.path,
                                        socketPath: "fixture", instructionsDirectory: root)
        func levels(at date: Date, reported: [String]?) throws -> String? {
            let command = try harness.command(for: agent, cwd: root.path, launch: launch,
                                              executable: root.appendingPathComponent("fixture"), environment: [:], now: date) {
                var rows = [ClaudeAccount.Model(id: "other", effortLevels: ["max"])]
                if let reported { rows.append(.init(id: "opus", effortLevels: reported)) }
                return rows
            }
            guard let index = command.argv.firstIndex(of: "--effort-levels") else { return nil }
            return command.argv[index + 1]
        }
        #expect(try levels(at: .now, reported: ["high"]) == "high")
        #expect(try levels(at: Date().addingTimeInterval(601), reported: ["low"]) == "low")
        #expect(try levels(at: Date().addingTimeInterval(601), reported: nil) == nil)
    }

    @Test func pickerEffortMustStillBeAuthorizedAtClaudeSpawn() throws {
        let root = try makeScratchDirectory("claude-spawn")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        let agent = Agent(name: "Test", spaceID: SpaceID(), tabID: TabID())
        let rows = ClaudeAccount.models(from: [["value": "opus", "supportedEffortLevels": ["off", "high"]]])
        let listing = ClaudeHarness.listing(rows)
        let model = "anthropic/opus"
        let pick = listing.launchThinking(.off, model: model)
        #expect(pick == .off)
        let launch = AgentHarnessLaunch(model: model, thinking: pick, userHome: root.path,
                                        socketPath: "fixture", instructionsDirectory: root)
        func command(_ current: [ClaudeAccount.Model]) throws -> SessionCommand {
            try harness.command(for: agent, cwd: root.path, launch: launch,
                                executable: root.appendingPathComponent("fixture"), environment: [:]) { current }
        }
        let args = try command(rows).argv
        let index = try #require(args.firstIndex(of: "--thinking"))
        #expect(args[index + 1] == "off")
        #expect(throws: LaunchInventory.Problem.unknownThinking) { try command([]) }
        #expect(throws: LaunchInventory.Problem.unsupportedThinking) {
            try command([.init(id: "opus", effortLevels: ["high"])])
        }
    }

    @Test func liveEffortIsRestrictedToTheChosenClaudeRow() throws {
        let root = try makeScratchDirectory("claude-effort")
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = ClaudeAccount.models(from: [
            ["value": "opus", "supportedEffortLevels": ["high", "ultra"]],
            ["value": "other", "supportedEffortLevels": ["low"]],
            ["value": "future", "supportedEffortLevels": ["ultra"]],
            ["value": "unknown"],
        ])
        for row in rows {
            let frames = Locked<[Data]>([])
            let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
            let adapter = try ClaudeAdapter(["--model", row.id, "--session", root.appendingPathComponent(row.id).path,
                                             "--effort-levels", row.effortLevels.joined(separator: ",")], relay: relay)
            func response(_ command: ClaudeAdapter.Frame) throws -> ClaudeAdapter.Frame {
                try adapter.receive(command)
                let data = try #require(frames.withValue { $0.last })
                return try #require(JSONSerialization.jsonObject(with: data) as? ClaudeAdapter.Frame)
            }
            let reply = try response(["type": "get_available_thinking_levels"])
            let expected = row.id == "opus" ? ["high"] : row.id == "other" ? ["low"] : []
            #expect((reply["data"] as? ClaudeAdapter.Frame)?["levels"] as? [String] == expected)
            for level in ["off", "low", "high", "ultra"] {
                let result = try response(["type": "set_thinking_level", "level": level])
                #expect(result["success"] as? Bool == expected.contains(level))
            }
        }
    }

    @Test func modelNamesAreScopedToTheirHarness() {
        let id = "anthropic/claude-opus-5-6"
        var listing = ModelListing(models: [id], defaultModel: id, names: [id: "Other name"])
        listing.add(ModelListing(models: [id], defaultModel: id, names: [id: "Opus 5.6"]), of: .claude)
        #expect(listing.names == [id: "Other name", "claude:" + id: "Opus 5.6"])
    }

    private struct NoKeys: ClaudeAPIKeyStore {
        func read() -> String? { nil }
        func write(_ key: String?) {}
    }

    @Test func aThreadsTemporaryFolderIsOutsideTheDataFolder() throws {
        let support = try makeScratchDirectory("claude-environment")
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appendingPathComponent("ClaudeCode")
        let outside = try makeScratchDirectory("claude-temporary")
        defer { try? FileManager.default.removeItem(at: outside) }
        let temporary = outside.appendingPathComponent("tmp", isDirectory: true)
        let account = ClaudeAccount(executable: root, root: root, keys: NoKeys(), temporary: temporary)
        #expect(try account.isolatedEnvironment() == [
            "HOME": root.path, "CLAUDE_CONFIG_DIR": root.appendingPathComponent("config").path,
            "TMPDIR": temporary.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "DISABLE_UPDATES": "1", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
            "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS": "1",
        ])
        let made = try FileManager.default.attributesOfItem(atPath: temporary.path)
        #expect(made[.posixPermissions] as? Int == 0o700)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tmp").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary.path)
        #expect(throws: (any Error).self, "a folder others can open is refused") { try account.isolatedEnvironment() }

        // The folder a thread really gets: asked of macOS, not created here.
        let main = try ClaudeAccount.temporaryDirectory(edition: .main)
        let nightly = try ClaudeAccount.temporaryDirectory(edition: .nightly)
        #expect(main != nightly && main.deletingLastPathComponent() == nightly.deletingLastPathComponent())
        for folder in [main, nightly] {
            #expect(folder.path.contains("/var/folders/"))
            #expect(!folder.path.contains("Application Support"))
            #expect(folder.path.utf8.count <= 70, "room below it for a Unix socket path")
        }
    }

    @Test func aBuiltInListIsToldFromACatalog() {
        func row(_ value: String, _ name: String) -> [String: Any] { ["value": value, "displayName": name] }
        let usual = row("default", "Default (recommended)")
        #expect(ClaudeAccount.isBuiltIn([usual, row("opus", "Opus"), row("haiku", "Haiku")]))
        #expect(!ClaudeAccount.isBuiltIn([usual, row("opus", "Opus 5.6"), row("claude-opus-5-5", "Opus 5.5")]))
        #expect(!ClaudeAccount.isBuiltIn([usual, row("opus", "Opus 5.6"), row("claude-next-1", "claude-next-1")]), "a model named by its id")
    }

    @Test func aBuiltInModelNewerThanTheShippedCatalogGoesByItsID() {
        let listed = ClaudeAccount.shipped(over: [.init(id: "claude-opus-9", effortLevels: ["low"], name: "Opus"),
                                                  .init(id: "claude-sonnet-5-6", effortLevels: [], name: "Sonnet")])
        #expect(listed.prefix(2).map(\.name) == [nil, "Sonnet 5.6"] && listed.first?.id == "claude-opus-9")
        #expect(listed.count == ClaudeAccount.shipped.count + 1)
    }

    @Test func noFallbackToPersonalCLIOrPiProvider() throws {
        let root = try makeScratchDirectory("missing-claude")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        #expect(try harness.models().models.isEmpty)
        #expect(!harness.continuesInterruptedTurns)
        #expect(harness.keepsGoals, "a goal moves to and from Claude Code: the host runs it there")
        let row = try #require(AgentHarnesses.rows([harness], switched: ["claude": true]).first { $0.id == "claude" })
        #expect(row.installed == false && !row.on && row.note == "Not installed")
        let old = Data(#"{"id":"pi","name":"Pi","note":"Built in","on":true}"#.utf8)
        #expect(try JSONDecoder().decode(HostSettings.Harness.self, from: old).installed == nil)
        #expect(harness.id.qualified("anthropic/sonnet") == "claude:anthropic/sonnet")
        #expect(AgentEngine.parse("anthropic/sonnet").engine == .pi)
        #expect(throws: AgentStartFailure.self) { try harness.check(model: "other/sonnet") }
        let agent = Agent(name: "Review", spaceID: SpaceID(), tabID: TabID())
        let launch = AgentHarnessLaunch(model: "anthropic/sonnet", thinking: .medium, userHome: root.path, socketPath: "fixture", instructionsDirectory: root)
        #expect(throws: AgentStartFailure.self) { try harness.command(for: agent, cwd: root.path, launch: launch) }
        #expect(harness.transcript(sessionID: "../other", cwd: root.path) == nil)
    }

    @Test func privateMCPConfigRespectsThreadAndServerAccess() throws {
        let root = try makeScratchDirectory("claude-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let harness = ClaudeHarness(support: root)
        var agent = Agent(name: "Review", spaceID: SpaceID(), tabID: TabID())
        var launch = AgentHarnessLaunch(model: "anthropic/sonnet", thinking: nil, userHome: root.path,
                                        socketPath: "fixture", instructionsDirectory: root)
        let secret = MCPPiConfig.secretPrefix + "1"
        launch.mcp.environment = [secret: "local-value", MCPPiConfig.secretPrefix + "2": "unused-value",
                                  "HOST": "example.test", "TOKEN": "remote-value"]
        launch.mcp.arguments = [
            #"{"name":"docs","url":"https://${HOST}/mcp","headers":{"Authorization":"Bearer ${TOKEN}"}}"#,
            #"{"name":"local","command":["tool","${\#(secret)}","; echo bad"],"cwd":"dir with spaces","env":{"BASE":"${HOME}","SHEPHERD_PRIVATE":"bad","ANTHROPIC_API_KEY":"bad","CLAUDE_CODE_OAUTH_TOKEN":"bad"}}"#,
            #"{"name":"shepherd","command":["duplicate"]}"#,
            #"{"name":"Shepherd","command":["duplicate"]}"#,
            #"{"name":"filtered","url":"https://example.test","tools":["search"]}"#,
            #"{"name":"excluded","command":["tool"],"exclude":["write"]}"#,
            #"{"name":"loop","command":["tool"],"readOnly":"no writes"}"#,
            #"{"name":"provider","url":"https://example.test","headers":{"Authorization":"${ANTHROPIC_API_KEY}"}}"#,
        ]
        let config = root.appendingPathComponent("ClaudeCode/threads/\(agent.effectivePiSessionID)/mcp.json")
        func build() throws -> [String: [String: Any]] {
            let command = try harness.command(for: agent, cwd: project.path, launch: launch,
                                              executable: root.appendingPathComponent("fixture"), environment: [:])
            #expect(command.env[secret] == nil)
            #expect(!command.argv.joined().contains("local-value"))
            let data = try Data(contentsOf: config)
            #expect(!String(decoding: data, as: UTF8.self).contains("unused-value"))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let servers = try #require(object["mcpServers"] as? [String: [String: Any]])
            if let relay = servers["shepherd"] {
                let raw = try #require(command.env[ClaudeToolRelay.idKey])
                let id = try #require(UUID(uuidString: raw))
                #expect(relay["command"] as? String == Bundle.main.executablePath)
                #expect(relay["timeout"] as? Int == KestrelLaunch.hostToolTimeout * 1000, "a question waits as long as the person takes")
                #expect(relay["args"] as? [String] == ["--claude-tools", ClaudeToolRelay(id: id).path])
            }
            return servers
        }
        let servers = try build()
        #expect(servers.keys.sorted() == ["docs", "local", "shepherd"])
        let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("mcp.json").path))
        let http = try #require(servers["docs"])
        #expect(http["type"] as? String == "http")
        #expect(http["url"] as? String == "https://example.test/mcp")
        #expect(http["headers"] as? [String: String] == ["Authorization": "Bearer remote-value"])
        let local = try #require(servers["local"])
        #expect(local["type"] as? String == "stdio")
        #expect(local["command"] as? String == "/bin/sh")
        let wrapper = "unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN; cd -- \"$1\" || exit 1; shift; exec \"$@\""
        let directory = project.appendingPathComponent("dir with spaces").standardizedFileURL.path
        #expect(local["args"] as? [String] == ["-c", wrapper, "mcp", directory, "tool", "${\(secret)}", "; echo bad"])
        #expect(local["env"] as? [String: String] == [secret: "local-value", "BASE": root.path,
                                                      "ANTHROPIC_API_KEY": "", "CLAUDE_CODE_OAUTH_TOKEN": ""])
        agent.sideChatOf = AgentID()
        #expect(try build().isEmpty)
        agent.sideChatOf = nil
        agent.coordinatorFor = ProjectID()
        #expect(try build().keys.sorted() == ["shepherd"])
        agent.coordinatorFor = nil
        launch.context.readOnly = true
        #expect(try build().keys.sorted() == ["shepherd"])
        harness.removeLaunchFiles(sessionID: agent.effectivePiSessionID)
        #expect(!FileManager.default.fileExists(atPath: config.path), "a deleted thread leaves no expanded secrets")
    }

    /// The host reads a thread's features from this environment (`KestrelFeatures`).
    @Test func anOrdinaryThreadGetsTheHostsGoalsAndHooks() throws {
        let root = try makeScratchDirectory("claude-features")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        var settings = AgentLaunchSettings()
        settings.goals = true
        func environment(_ change: (inout Agent) -> Void = { _ in }) throws -> [String: String] {
            var agent = Agent(name: "Review", spaceID: SpaceID(), tabID: TabID())
            change(&agent)
            var launch = AgentHarnessLaunch(model: "anthropic/sonnet", thinking: nil, userHome: root.path,
                                            socketPath: "fixture", instructionsDirectory: root)
            launch.toolEnvironment = AgentHarnessLaunch.tools(for: agent, settings: settings, isAutomation: false, driver: nil)
            launch.toolEnvironment[HooksExtension.environmentKey] = "/hooks"
            return try harness.command(for: agent, cwd: root.path, launch: launch,
                                       executable: root.appendingPathComponent("fixture"), environment: [:]).env
        }
        let thread = try environment()
        #expect(thread[GoalExtension.environmentKey] == "1" && thread["SHEPHERD_GOALS_ENABLED"] == "1")
        #expect(thread[HooksExtension.environmentKey] == "/hooks")
        #expect(KestrelHooks.ownPath(thread.merging(["PATH": "/usr/bin:/bin"]) { $1 }) == nil, "a hook runs with the person's PATH, not Claude Code's")
        #expect(KestrelHooks.ownPath(["PATH": "/tools", "SHEPHERD_HARNESS_ENGINE": "kestrel"]) == "/tools")
        let sideChat = try environment { $0.sideChatOf = AgentID() }
        #expect(sideChat[GoalExtension.environmentKey] != "1" && sideChat[HooksExtension.environmentKey] == nil)
        #expect(try environment { $0.coordinatorFor = ProjectID() }[GoalExtension.environmentKey] != "1")
    }

    @Test func portableHistorySurvivesAChangeOfWorkspaceAndHarness() async throws {
        let root = try makeScratchDirectory("claude-handoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        let folder = root.appendingPathComponent("ClaudeCode/threads/thread-a")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let seed = root.appendingPathComponent("from-pi.json")
        let question = #"{"role":"user","timestamp":100,"content":[{"type":"text","text":"Which date?"}]}"#
        let answer = #"{"role":"assistant","timestamp":200,"content":[{"type":"text","text":"Friday."}]}"#
        try Data("{\"messages\":[\(question),\(answer)]}".utf8).write(to: seed)
        let args = ["--session", folder.appendingPathComponent("messages.jsonl").path, "--model", "sonnet", "--seed-history", seed.path]
        _ = try ClaudeAdapter(args)
        _ = try ClaudeAdapter(args)
        let file = try #require(harness.transcript(sessionID: "thread-a", cwd: "/new-workspace"))
        let snapshot = try #require(KestrelSessionFile.preview(transcript: file, sessionID: "thread-a", model: "anthropic/sonnet", thinking: nil, originStore: nil))
        #expect(snapshot.messages.map(\.role) == ["user", "assistant"])
        #expect(snapshot.messages.last?.blocks.last?.text == "Friday.")
        let copy = KestrelSessionFile.transcriptSnapshot(transcript: file, sessionID: "thread-a", beforeEntryID: nil, origins: nil)
        guard case .snapshot(let page) = copy else { Issue.record("Copy Transcript failed"); return }
        #expect(page.messages.count == 2)
        #expect(KestrelSessionFile.transcriptText(file: file, sessionID: "s", origins: nil) == "user: Which date?\n\nassistant: Friday.")
        let sessions = root.appendingPathComponent("pi/sessions")
        let id = AgentID()
        let found = await PaletteContentSearch.search(query: "friday", agents: [(id, "thread-a", root.path)], sessionsRoot: sessions,
                                                      claude: (harness, [id]))
        #expect(found.map(\.agentID) == [id], "⌘K reads what Claude Code keeps")
        let forked = try harness.fork(sessionID: "thread-a", cwd: root.path, sessionsRoot: sessions)
        let child = try #require(forked)
        #expect(child != "thread-a")
        let imported = try #require(PiSessionFile.file(sessionID: child, cwd: root.path, sessionsRoot: sessions))
        #expect(PiSessionFile.transcript(file: imported, sessionID: "s", origins: nil)?.contains("Friday.") == true)
        let back = try #require(HarnessHistory.seed(transcript: file))
        let saved = try JSONSerialization.jsonObject(with: back) as? [String: Any]
        #expect((saved?["messages"] as? [Any])?.count == 2)
    }

    @Test func subscriptionObservationsAreSeparateFromKeysAndOldLogins() throws {
        let root = try makeScratchDirectory("claude-usage")
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = try ClaudeUsage.generation(home: root)
        var env = ["HOME": root.path, "SHEPHERD_CLAUDE_USAGE": generation.uuidString]
        func record(_ type: String, _ fraction: Any, _ time: Double, _ reset: Double) {
            let info: [String: Any] = ["rateLimitType": type, "utilization": fraction, "resetsAt": reset, "status": "allowed"]
            ClaudeUsage.observe(["type": "rate_limit_event", "rate_limit_info": info], environment: env, now: time)
        }
        record("five_hour", 0.25, 110, 200)
        record("five_hour", 0.02, 100, 200)
        record("seven_day", 0.5, 120, 500)
        record("seven_day_sonnet", true, 125, 500)
        record("unknown", 0.2, 130, 500)
        env["ANTHROPIC_API_KEY"] = "fixture"
        record("seven_day", 1, 135, 500)
        let windows = ClaudeUsage.current(home: root, now: 140).map(\.window)
        #expect(windows.map(\.name) == ["5-hour", "Week"])
        #expect(windows.map(\.usedPercent) == [25, 50])
        #expect(ClaudeUsage.current(home: root, now: 200).map(\.window.name) == ["Week"])
        env["ANTHROPIC_API_KEY"] = nil
        try ClaudeUsage.clear(home: root)
        record("seven_day", 0.5, 150, 500)
        #expect(ClaudeUsage.current(home: root, now: 160).isEmpty)
    }

    /// Claude Code's `get_usage` answer, the shape 2.1.354 returned for a Max plan: percentages
    /// and ISO dates, unknown keys and empty windows alongside.
    @Test func planLimitsFromGetUsage() throws {
        let root = try makeScratchDirectory("claude-get-usage")
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = try ClaudeUsage.generation(home: root)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z")).timeIntervalSince1970
        let limits: [String: Any] = [
            "five_hour": NSNull(),
            "seven_day": ["utilization": 7, "resets_at": "2026-12-22T22:00:00+00:00"],
            "seven_day_opus": ["utilization": 40.5, "resets_at": "2026-12-23T01:00:00.123Z"],
            "seven_day_sonnet": ["utilization": 150, "resets_at": "2026-12-23T01:00:00Z"],
            "nimbus_quill": ["utilization": 3, "resets_at": "2026-12-23T01:00:00Z"],
            "extra_usage": ["utilization": 0, "resets_at": NSNull()],
        ]
        ClaudeUsage.record(limits, home: root, generation: generation, now: now)
        let windows = ClaudeUsage.current(home: root, now: now + 1).map(\.window)
        #expect(windows.map(\.name) == ["Week", "Opus week"])
        #expect(windows.map(\.usedPercent) == [7, 40.5])
        // A reading for a login that has since signed out is dropped.
        try ClaudeUsage.clear(home: root)
        ClaudeUsage.record(limits, home: root, generation: generation, now: now)
        #expect(ClaudeUsage.current(home: root, now: now + 1).isEmpty)
    }
}
