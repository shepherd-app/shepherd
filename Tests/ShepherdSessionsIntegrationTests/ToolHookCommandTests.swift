// The command Muse Code and Codex run as Shepherd's hook, run by a real shell.

import Foundation
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite struct ToolHookCommandTests {
    private static func command(_ helper: String, _ harness: ToolHookHarness = .muse) throws -> String {
        let settings = harness.settings(helper)
        let groups = try #require(settings["PreToolUse"] as? [[String: Any]])
        let handlers = try #require(groups.first?["hooks"] as? [[String: Any]])
        return try #require(handlers.first?["command"] as? String)
    }

    @Test(arguments: ["'/nonexistent/Shepherd' --tool-hook '/tmp/none.sock'", "false", "sh -c 'kill -9 $$'"])
    func aHookThatCantRunBlocksTheCall(_ helper: String) throws {
        let result = shRunner(try Self.command(helper), cwd: nil)
        #expect(result.status == 2)
        #expect(result.stderr.contains("Shepherd's hook couldn't run, so this call was blocked."))
    }

    @Test(arguments: [ToolHookHarness.muse, .codex])
    func aHookThatSaysSomethingElseAndSucceedsBlocksTheCall(_ harness: ToolHookHarness) throws {
        for bad in ["echo junk", "printf '   '", "printf '[]'", "echo '{not json'", #"printf '{"a":1}\njunk'"#] {
            let result = shRunner(try Self.command(bad, harness), cwd: nil)
            #expect(result.status == 2, "expected block for: \(bad)")
            #expect(result.stdout.isEmpty, "expected no stdout for: \(bad)")
            #expect(result.stderr.contains("Shepherd's hook couldn't run, so this call was blocked."), "expected notice for: \(bad)")
        }
        let silent = shRunner(try Self.command("true", harness), cwd: nil)
        #expect(silent.status == 0 && silent.stdout.isEmpty && silent.stderr.isEmpty)
        let trailingNewline = shRunner(try Self.command("printf '%s\n' '{\"ok\":true}'", harness), cwd: nil)
        #expect(trailingNewline.status == 0 && trailingNewline.stdout == #"{"ok":true}"# && trailingNewline.stderr.isEmpty)
    }

    /// Codex runs it from a `zsh -c` that reads Shepherd's `.zshenv`, which must add nothing to what the hook says.
    @Test func thePersonsShellFilesStayOutOfAHooksAnswer() throws {
        let home = try makeScratchDirectory("hook-zsh")
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("echo noise\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        let dot = home.appendingPathComponent("zsh", isDirectory: true)
        try FileManager.default.createDirectory(at: dot, withIntermediateDirectories: true)
        try Data(CommandEnvironment.zshenv.utf8).write(to: dot.appendingPathComponent(".zshenv"))
        let hook = try Self.command(#"printf '%s' '{}'; : --tool-hook '/tmp/s'"#, .codex)
        let shell = "HOME='\(home.path)' ZDOTDIR='\(dot.path)' /bin/zsh -c '" + hook.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        let result = shRunner(shell, cwd: nil)
        #expect(result.status == 0 && result.stdout == "{}")
    }

    @Test func aHooksOwnAnswerPassesThroughUnchanged() throws {
        let allowed = shRunner(try Self.command(#"printf '%s' '{"it'\''s":1}'"#), cwd: nil)
        #expect(allowed.status == 0 && allowed.stdout == #"{"it's":1}"# && allowed.stderr.isEmpty)
        let fromStdin = shRunner(#"printf '%s' '{"from":"stdin"}' | "# + (try Self.command("cat", .codex)), cwd: nil)
        #expect(fromStdin.status == 0 && fromStdin.stdout == #"{"from":"stdin"}"# && fromStdin.stderr.isEmpty)
        let denied = shRunner(try Self.command("sh -c 'echo no >&2; exit 2'"), cwd: nil)
        #expect(denied.status == 2 && denied.stdout.isEmpty && denied.stderr == "no\n")
    }
}
