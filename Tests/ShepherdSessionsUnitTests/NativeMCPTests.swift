import Foundation
import Testing
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Native services without a pi engine")
struct NativeMCPTests {
    @Test func profilesUseHostRulesAndPreserveDiagnostics() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = PiSetup(engine: .missing(app: root), home: root.appendingPathComponent("pi"), userHome: root.path)
        let store = SubagentDefinitionsStore(pi: setup, parserSource: "not a script")
        let initial = try store.snapshot()
        #expect(initial.count == 4 && initial.allSatisfy { $0.isDefault && $0.error == nil })
        let text = "---\nname: inspect\ndescription: Check files\ntools: [read, missing]\ncontext: fork\ndisabled: true\n---\nInspect files."
        let saved = try store.save("custom/check.md", text: text, expected: nil)
        let rows = try store.snapshot()
        let row = try #require(rows.first { $0.file == saved.file })
        #expect(row.fingerprint == saved.fingerprint && row.name == "inspect" && row.disabled == true)
        #expect(row.unavailableTools == ["missing"] && row.context == "fork")
        try Data(text.utf8).write(to: store.directory.appendingPathComponent("duplicate.md"))
        try Data("broken".utf8).write(to: store.directory.appendingPathComponent("broken.md"))
        let after = try store.snapshot()
        #expect(after.filter { $0.error == "Duplicate subagent name: inspect" }.count == 2)
        #expect(after.first { $0.file == "broken.md" }?.error != nil)
        #expect(!FileManager.default.fileExists(atPath: setup.home.path))
    }

    @Test func sharedCredentialsAreScopedPrivateAndNonDestructive() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("mcp-auth.json")
        let store = NativeMCPStore(home: root)
        var a = KestrelMCP.SignIn(name: "my-service", url: "https://EXAMPLE.org:443", space: "/a")
        var b = a; b.space = "/b"
        let state = Data(#"{"tokens":{"access_token":"sample"},"unknown":42}"#.utf8)
        try store.write(state, for: a)
        #expect(try store.read(a) == state)
        #expect(try store.read(b) == nil)
        #expect(KestrelMCPCredentials.Stored.read(a, piHome: root)?.token == "sample")
        try store.write(state, for: b)
        try store.write(nil, for: a)
        #expect(try store.read(a) == nil)
        #expect(try store.read(b) == state)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        a.space = nil
        let malformed = Data("[invalid".utf8)
        try malformed.write(to: file)
        #expect(throws: NativeMCPStore.Failure.self) { try store.write(state, for: a) }
        #expect(try Data(contentsOf: file) == malformed)
    }

    @Test func listsPagesAndPreservesStructuredToolResults() throws {
        var list = NativeMCP.Exchange()
        let hello = Data(#"{"id":1,"result":{"protocolVersion":"2025-06-18"}}"#.utf8)
        #expect(try list.receive(hello).count == 2)
        #expect(try list.receive(Data(#"{"id":1,"result":{}}"#.utf8)).isEmpty)
        #expect(try list.receive(Data(#"{"id":2,"result":{"tools":[{"name":"first"}],"nextCursor":"next"}}"#.utf8)).count == 1)
        _ = try list.receive(Data(#"{"id":3,"result":{"tools":[{"name":"second"}]}}"#.utf8))
        #expect(try JSONDecoder().decode([String].self, from: #require(list.result)) == ["first", "second"])
        var call = NativeMCP.Exchange(call: .init(server: "example", tool: "metric", arguments: Data("{}".utf8)))
        _ = try call.receive(hello)
        _ = try call.receive(Data(#"{"id":2,"result":{"structuredContent":{"value":44},"content":[{"type":"text","text":"12"}]}}"#.utf8))
        #expect(try LoopMCP.number(in: #require(call.result), path: "value") == 44)
    }

    @Test func loginEnvironmentSkipsWhatStartupFilesPrint() {
        let output = Data("welcome=back\n\0PATH=/opt/bin:/usr/bin\0PWD=/somewhere\0SHLVL=1\0EMPTY=\0PAIR=a=b\0bye".utf8)
        #expect(LoginShell.variables(output) == ["PATH": "/opt/bin:/usr/bin", "EMPTY": "", "PAIR": "a=b"])
    }

    @Test func projectCommandsDoNotInheritSettingsSecrets() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = PiHome(directory: root, engine: .missing(app: root), userHome: root.path)
        let candidate = KestrelMCP.Candidate(name: "example", entry: ["command": "tool", "env": ["TOKEN": "${SHEPHERD_MCP_SECRET_ONE:-empty}"]], source: .space)
        let server = try NativeMCP.server(candidate, home: home, cwd: root.path, environment: ["SHEPHERD_MCP_SECRET_ONE": "private"], timeout: 5)
        guard case .stdio(_, _, let env) = server.endpoint else { Issue.record("Not a local server"); return }
        #expect(env["TOKEN"] == "empty" && env["SHEPHERD_MCP_SECRET_ONE"] == nil)
    }

    @Test func aKeychainSecretSavedSinceTheThreadStartedIsNamedInWords() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = PiHome(directory: root, engine: .missing(app: root), userHome: root.path)
        let candidate = KestrelMCP.Candidate(name: "example", entry: ["command": "tool", "env": ["TOKEN": "${SHEPHERD_MCP_SECRET_EXAMPLE_TOKEN}"]], source: .settings)
        let error = #expect(throws: (any Error).self) {
            try NativeMCP.server(candidate, home: home, cwd: root.path, environment: [:], timeout: 5)
        }
        let text = error.map { String(describing: $0) } ?? ""
        #expect(text.contains("Restart the thread") && !text.contains("SHEPHERD_MCP_SECRET"), "\(text)")
    }
}
