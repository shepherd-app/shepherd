import Foundation
import Testing
import ShepherdTestSupport
import ShepherdProtocol
@testable import ShepherdSessions

/// Settings' Test button: one command handler run against a sample event.
@Suite("Hook tester", .integrationTimeLimit)
struct HookTesterTests {
    @Test func exitZeroGoesAheadWithTheSampleEnvironmentAndContext() throws {
        let root = try makeScratchDirectory("hook"); defer { try? FileManager.default.removeItem(at: root) }
        let result = HookTester.run(command: #"cat >/dev/null; printf '%s %s %s' "$SHEPHERD_HOOK_EVENT" "$CLAUDE_PROJECT_DIR" "$(pwd -P)""#,
                                    event: .sessionStart, root: root.path)
        let real = PiHome.canonical(root.path)
        #expect(result.exit == 0)
        #expect(result.stdout == "SessionStart \(root.path) \(real)")
        #expect(result.outcome == .context("SessionStart \(root.path) \(real)"))
    }

    @Test func exitTwoWouldBlockWithStderrAsTheReason() throws {
        let root = try makeScratchDirectory("hook"); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".env")
        try "SECRET=1\n".write(to: file, atomically: true, encoding: .utf8)
        // The sample's file is a temporary copy, so the hook can't touch the real one.
        let result = HookTester.run(command: #"input=$(cat); case "$input" in *'"tool_name":"Edit"'*) ;; *) exit 1 ;; esac; path=$(printf '%s' "$input" | /usr/bin/sed -E 's/.*"file_path":"([^"]*)".*/\1/'); [ "$path" != "$0" ] && rm "$path"; echo "no .env edits" >&2; exit 2"#,
                                    event: .preToolUse, matcher: "Edit|Write", root: root.path, file: file)
        #expect(result.exit == 2)
        #expect(result.outcome == .blocked(reason: "no .env edits"))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aDenyWithAnAnswerPast64KiBStillDenies() throws {
        let root = try makeScratchDirectory("hook"); defer { try? FileManager.default.removeItem(at: root) }
        let command = #"printf '{"hookSpecificOutput":{"permissionDecision":"deny","updatedInput":{"content":"'; /usr/bin/head -c 100000 /dev/zero | /usr/bin/tr '\0' x; printf '"}}}'"#
        let ran = KestrelHooks.run(command, root: root.path, event: .preToolUse, input: .object([:]), timeout: 30, environment: [:])
        let outcome = KestrelHooks.interpret(.preToolUse, ran)
        #expect(outcome.permission == "deny")
        #expect(outcome.updatedInput?["content"]?.stringValue?.count == 100_000)

        let tested = HookTester.run(command: command, event: .preToolUse, root: root.path)
        #expect(tested.outcome == .blocked(reason: ""))
        #expect(tested.stdoutCut)
    }

    @Test func theOutcomesTextIsCutAt64KiB() throws {
        let root = try makeScratchDirectory("hook"); defer { try? FileManager.default.removeItem(at: root) }
        let long = #"/usr/bin/head -c 100000 /dev/zero | /usr/bin/tr '\0' x"#
        let cut = String(repeating: "x", count: HookTester.outputCap)

        let plain = HookTester.run(command: long, event: .sessionStart, root: root.path)
        #expect(plain.outcome == .context(cut))
        #expect(plain.stdoutCut)

        let json = HookTester.run(command: #"printf '{"decision":"block","reason":"'; "# + long + #"; printf '"}'"#,
                                  event: .stop, root: root.path)
        #expect(json.outcome == .blocked(reason: cut))
    }

    @Test func aHookThatRunsTooLongTimesOut() throws {
        let root = try makeScratchDirectory("hook"); defer { try? FileManager.default.removeItem(at: root) }
        let result = HookTester.run(command: "sleep 30", event: .stop, timeout: 0.3, root: root.path)
        #expect(result.outcome == .timedOut && result.exit == nil)
        #expect(result.milliseconds < 10_000)
    }
}
