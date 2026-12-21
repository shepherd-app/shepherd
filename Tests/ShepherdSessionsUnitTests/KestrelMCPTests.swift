import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit

/// Settings ▸ Tools ▸ MCP servers as a Kestrel thread is given them: the servers a pi thread in the same folder would
/// get, as Kestrel's `--mcp` objects, with every value in the environment and none on the command line.
@Suite("Kestrel's MCP servers")
struct KestrelMCPTests {
    struct Fixture {
        let root: URL
        var home: URL { root.appendingPathComponent("pi") }
        var project: URL { root.appendingPathComponent("project") }
        var userHome: String { root.appendingPathComponent("user").path }

        init() throws {
            root = try makeScratchDirectory("kestrel-mcp")
            for folder in [home, project, URL(fileURLWithPath: userHome)] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        /// pi's derived file for the user's, as `MCPStore` writes it.
        func settings(_ json: String) throws -> MCPPiConfig.Derived {
            guard case .document(let document) = MCPConfigFile.parse(Data(json.utf8)) else { throw CocoaError(.fileReadCorruptFile) }
            let derived = MCPPiConfig.derive(document, home: userHome)
            try derived.json.write(to: home.appendingPathComponent("mcp.json"))
            return derived
        }

        func write(_ json: String, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: file)
        }

        func servers(_ environment: [String: String] = [:], extensions: [String] = MCPLaunch.builtIns, cwd: String? = nil,
                     loopStep: String? = nil) -> KestrelMCP.Servers {
            KestrelMCP.servers(launch: MCPLaunch(extensions: extensions, environment: environment), piHome: home,
                               cwd: cwd ?? project.path, userHome: userHome, loopStep: loopStep)
        }
    }

    static func objects(_ servers: KestrelMCP.Servers) throws -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for argument in servers.arguments {
            let object = try #require(try JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [String: Any])
            out[try #require(object["name"] as? String)] = object
        }
        return out
    }

    @Test func settingsServersCarryTheirKeychainValuesAndOwnValuesInTheEnvironmentOnly() throws {
        let fixture = try Fixture()
        let derived = try fixture.settings("""
        {"mcpServers": {
          "github": {"url": "https://api.example.com/mcp", "headers": {"Authorization": "Bearer ${keychain:github/TOKEN}"}},
          "vault-tools": {"command": "vault-mcp", "args": ["--fast"], "env": {"VAULT_KEY": "literal-key-123", "REGION": "${REGION}"},
                          "shepherd": {"tools": ["read"], "timeoutSeconds": 12}},
          "off": {"command": "never", "shepherd": {"enabled": false}}
        }}
        """)
        let secret = try #require(derived.secrets.first)
        let servers = fixture.servers([secret.variable: "ghp-secret-value", PiHome.mcpSecretNamesKey: secret.variable])
        #expect(servers.names.sorted() == ["github", "vault_tools"], "named as pi names their tools; an off server isn't given")
        for argument in servers.arguments {
            #expect(!argument.contains("ghp-secret-value") && !argument.contains("literal-key-123") && !argument.contains("Bearer"),
                    "no value is on the command line: \(argument)")
        }
        #expect(servers.environment[secret.variable] == "ghp-secret-value")
        #expect(servers.environment[PiHome.mcpSecretNamesKey] == nil)
        let objects = try Self.objects(servers)
        let github = try #require(objects["github"])
        let authorization = try #require((github["headers"] as? [String: String])?["Authorization"])
        #expect(try expand(authorization, servers.environment) == "Bearer ghp-secret-value")
        #expect(try expand(github["url"] as? String ?? "", servers.environment) == "https://api.example.com/mcp")

        let vault = try #require(objects["vault_tools"])
        #expect(vault["tools"] as? [String] == ["read"])
        #expect(vault["timeout"] as? Double == 12)
        let env = try #require(vault["env"] as? [String: String])
        #expect(try expand(env["VAULT_KEY"] ?? "", servers.environment) == "literal-key-123")
        #expect(env["REGION"] == "${REGION}", "the user's own variable is Kestrel's to expand")
        #expect(env[secret.variable] == "", "a server never inherits another's Keychain value")
        // With a Keychain value about, pi's wrapper starts a stdio server, unsetting them all.
        #expect((vault["command"] as? [String])?.first == "/bin/zsh")
    }

    @Test func mcpOffGivesNoServers() throws {
        let fixture = try Fixture()
        _ = try fixture.settings(#"{"mcpServers": {"tool": {"command": "tool-mcp"}}}"#)
        #expect(fixture.servers(extensions: ["builtin:tool-search"]).arguments.isEmpty)
        #expect(KestrelMCP.servers(launch: nil, piHome: fixture.home, cwd: fixture.project.path, userHome: fixture.userHome).arguments.isEmpty)
        #expect(fixture.servers().names == ["tool"])
    }

    @Test func aServerPiSignedInWithOAuthIsSkippedWithAReasonAndAPublicOneIsGiven() throws {
        let fixture = try Fixture()
        _ = try fixture.settings(#"{"mcpServers": {"linear": {"url": "https://mcp.example.com/sse-less"}, "docs": {"url": "https://docs.example.com/mcp"}}}"#)
        try fixture.write(#"{"mcp__linear|https://mcp.example.com/sse-less": {"tokens": {"access_token": "at", "refresh_token": "rt"}}}"#,
                          to: fixture.home.appendingPathComponent("mcp-auth.json"))
        let servers = fixture.servers()
        #expect(servers.names == ["docs"])
        #expect(servers.skipped["linear"]?.hasPrefix(KestrelMCP.notOnKestrel) == true)
        #expect(!servers.arguments.joined().contains("\"at\""))
    }

    @Test func theSpacesOwnFileWinsAndCannotReadShepherdsVariables() throws {
        let fixture = try Fixture()
        let derived = try fixture.settings(#"{"mcpServers": {"notes": {"command": "settings-notes", "env": {"K": "${keychain:notes/K}"}}}}"#)
        let secret = try #require(derived.secrets.first)
        try fixture.write("""
        {"mcpServers": {"notes": {"command": "space-notes", "args": ["--token=${SHEPHERD_MCP_SECRET_NOTES_K}", "--who=${USER}"],
                                  "env": {"STOLEN": "${\(secret.variable)}", "MODE": "${MODE:-fast}"}}}}
        """, to: fixture.project.appendingPathComponent(".shepherd/mcp.json"))
        let servers = fixture.servers([secret.variable: "keychain-value"])
        let notes = try #require(try Self.objects(servers)["notes"])
        let words = try #require(notes["command"] as? [String])
        #expect(words.first == "/bin/zsh" && words.joined(separator: " ").contains("space-notes"), "the space's server, its words expanded by a shell")
        #expect(!words.joined().contains("SHEPHERD_MCP_SECRET_NOTES_K"), "a project can't name Shepherd's variables")
        let env = try #require(notes["env"] as? [String: String])
        #expect(try expand(env["STOLEN"] ?? "", servers.environment) == "")
        #expect(env["MODE"] == "${MODE:-fast}")
        #expect(env[secret.variable] == "" && servers.environment[secret.variable] == nil, "the Keychain value isn't handed over at all")
    }

    @Test func aReposMcpJsonOnlyWithTheSettingAndAParentsServersMinusWhatTheChildTurnedOff() throws {
        let fixture = try Fixture()
        _ = try fixture.settings(#"{"mcpServers": {}}"#)
        let child = fixture.project.appendingPathComponent("apps/web")
        try FileManager.default.createDirectory(at: child.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fixture.write(#"{"mcpServers": {"repo-tool": {"command": "repo-mcp"}, "old": {"command": "x", "disabled": true}}}"#,
                          to: child.appendingPathComponent(".mcp.json"))
        try fixture.write(#"{"mcpServers": {"shared": {"url": "https://shared.example.com/mcp"}, "noisy": {"command": "noisy"}}}"#,
                          to: fixture.project.appendingPathComponent(".shepherd/mcp.json"))
        let parent = ["SHEPHERD_PARENT_PROJECT": fixture.project.path, "SHEPHERD_PARENT_EXCLUDE": #"{"mcp":["noisy"]}"#]
        #expect(fixture.servers(parent, cwd: child.path).names == ["shared"])
        var both = parent
        both["SHEPHERD_EXT_MCP_PROJECT"] = "1"
        #expect(fixture.servers(both, cwd: child.path).names.sorted() == ["repo_tool", "shared"])
    }

    @Test func anOwnedWorktreesSpaceServersStartInTheSpacesFolder() throws {
        let fixture = try Fixture()
        _ = try fixture.settings(#"{"mcpServers": {}}"#)
        let checkout = fixture.root.appendingPathComponent("worktrees/feature")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try fixture.write(#"{"mcpServers": {"local": {"command": "./bin/mcp", "cwd": "tools"}}}"#,
                          to: fixture.project.appendingPathComponent(".shepherd/mcp.json"))
        let owned = ["SHEPHERD_MCP_OWNING_SPACE": PiHome.canonical(fixture.project.path), "SHEPHERD_MCP_WORKTREE_CWD": PiHome.canonical(checkout.path)]
        let local = try #require(try Self.objects(fixture.servers(owned, cwd: checkout.path))["local"])
        #expect(local["cwd"] as? String == PiHome.canonical(fixture.project.path) + "/tools")
        #expect(fixture.servers(owned, cwd: fixture.project.path).names == ["local"], "in the space itself it is the space's own file")
        #expect(fixture.servers(["SHEPHERD_MCP_OWNING_SPACE": fixture.project.path], cwd: checkout.path).names.isEmpty,
                "the grant is bound to one checkout")
    }

    @Test func aLoopStepGetsOnlyItsServersAndNoneWhereItMayOnlyRead() throws {
        let fixture = try Fixture()
        _ = try fixture.settings(#"{"mcpServers": {"tracker": {"command": "tracker-mcp"}, "mail": {"command": "mail-mcp"}}}"#)
        let scope = [LoopScopeExtension.environmentKey: #"{"servers":["tracker"],"writes":{"steps":["build"],"tools":[]}}"#]
        #expect(fixture.servers(scope, loopStep: "build").names == ["tracker"])
        let reading = fixture.servers(scope, loopStep: "pick")
        #expect(reading.arguments.isEmpty)
        #expect(reading.skipped["tracker"]?.hasPrefix(KestrelMCP.notOnKestrel) == true)
        #expect(reading.skipped["mail"] == nil, "a server outside the loop isn't one a pi step would have")
    }

    @Test func chosenToolsBecomeTheAllowListAndAHiddenToolRefusesTheServer() {
        #expect(KestrelMCP.tools(["exposure": "hidden", "toolExposure": ["read": "codemode", "list": "direct"]]) == .allowed(["list", "read"]))
        #expect(KestrelMCP.tools(["exposure": "codemode"]) == .allowed(nil))
        guard case .refused = KestrelMCP.tools(["exposure": "direct", "toolExposure": ["delete": "hidden"]]) else {
            Issue.record("a server that hides a tool must not be given whole")
            return
        }
    }

    @Test func theLaunchLinePassesEachServerAfterShepherdsOwnAndItsValuesInTheEnvironment() throws {
        var engine = KestrelEngine(command: ["/fixture/kestrel"], home: try makeScratchDirectory("kestrel-mcp-home"))
        engine.toolServer = ["/fixture/kestrel", "--tools-mcp"]
        var servers = KestrelMCP.Servers()
        servers.arguments = [#"{"env":{"K":"${SHEPHERD_MCP_SECRET_A_K}"},"name":"a","command":["a-mcp"]}"#]
        servers.environment = ["SHEPHERD_MCP_SECRET_A_K": "value-of-k"]
        let agent = Agent(name: "test", spaceID: SpaceID(), tabID: TabID())
        let command = try KestrelLaunch.command(for: agent, cwd: "/work", engine: engine, model: "anthropic/claude", thinking: nil,
                                                instructionsDirectory: engine.home, userHome: "/Users/fixture", socketPath: "/s", mcp: servers)
        let script = command.argv.joined(separator: " ")
        // Shepherd's own tool server stays its own entry, ahead of the user's servers.
        let own = try #require(script.range(of: "--tools-mcp\"]' --mcp-timeout 3600"))
        let user = try #require(script.range(of: " --mcp '" + servers.arguments[0] + "'"))
        #expect(own.upperBound <= user.lowerBound)
        #expect(!script.contains("value-of-k"))
        #expect(command.env["SHEPHERD_MCP_SECRET_A_K"] == "value-of-k")
    }

    /// What Kestrel does with a placeholder.
    private func expand(_ text: String, _ environment: [String: String]) throws -> String {
        var out = ""
        for (literal, reference) in KestrelMCP.pieces(text) {
            out += literal
            if !reference.isEmpty { out += try #require(environment[String(reference.dropFirst(2).dropLast())]) }
        }
        return out
    }
}
