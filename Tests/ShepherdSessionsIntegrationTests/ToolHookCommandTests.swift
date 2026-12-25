// The command Muse Code runs as Shepherd's hook, run by a real shell.

import Foundation
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite struct ToolHookCommandTests {
    private static func museCommand(_ helper: String) throws -> String {
        let settings = ToolHookHarness.muse.settings(helper)
        let groups = try #require(settings["PreToolUse"] as? [[String: Any]])
        let handlers = try #require(groups.first?["hooks"] as? [[String: Any]])
        return try #require(handlers.first?["command"] as? String)
    }

    @Test(arguments: ["'/nonexistent/Shepherd' --tool-hook '/tmp/none.sock'", "false", "sh -c 'kill -9 $$'"])
    func aHookThatCantRunBlocksTheCall(_ helper: String) throws {
        let result = shRunner(try Self.museCommand(helper), cwd: nil)
        #expect(result.status == 2)
        #expect(result.stderr.contains("Shepherd's hook couldn't run, so this call was blocked."))
    }

    @Test func aHooksOwnAnswerPassesThroughUnchanged() throws {
        let allowed = shRunner(try Self.museCommand(#"printf '%s' '{"it'\''s":1}'"#), cwd: nil)
        #expect(allowed.status == 0 && allowed.stdout == #"{"it's":1}"# && allowed.stderr.isEmpty)
        let denied = shRunner(try Self.museCommand("sh -c 'echo no >&2; exit 2'"), cwd: nil)
        #expect(denied.status == 2 && denied.stderr == "no\n")
    }
}
