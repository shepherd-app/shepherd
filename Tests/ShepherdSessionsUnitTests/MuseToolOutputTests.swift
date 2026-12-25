import Foundation
import Testing
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions

/// What Muse Code's tools answer reads in words, live and saved.
@Suite("Muse Code tool answers")
struct MuseToolOutputTests {
    private static let goal = #"{"goal":{"session_id":"s","goal_id":"g","objective":"Keep tidy","status":"active","percent_complete":20,"current_work":"reading","next_work":null,"token_budget":1000,"tokens_used":15}}"#

    /// Answers as Muse Code 1.5 gives them.
    static let answers: [(tool: String, args: String, output: String, shown: String)] = [
        ("write_todos", #"{"todos":[{"content":"Read notes","status":"completed"},{"text":"Ship it","status":"in_progress"}]}"#,
         #"{"ok":true,"revision":1,"items":2}"#, "Completed: Read notes\nIn progress: Ship it"),
        ("add_memory", "{}", #"{"success":true,"path":"a.md","operation":"add","message":"memory note written"}"#, "Memory note written"),
        ("read_memory", "{}", #"{"success":true,"path":"a.md","content":"Cedar uses tabs.","truncated":false}"#, "Cedar uses tabs."),
        ("create_goal", "{}", goal, "Keep tidy\nActive · 20% complete\nNow: reading\nTokens: 15 of 1000"),
        ("get_goal", "{}", #"{"goal":null}"#, "No goal is set"),
        ("cron_list", "{}", #"{"jobs":[{"id":"46","cron":"0 9 * * *","schedule":"Every day at 9:00 AM","prompt":"Check","recurring":true}]}"#,
         "Every day at 9:00 AM · Check (46)"),
        ("cron_list", "{}", #"{"jobs":[]}"#, "No scheduled prompts"),
        ("work_list", "{}", #"{"wait_guidance":"Do not call work_status.","items":[{"work_id":"work.v1.x","display_label":"watch the build","status":"active"}],"next_after_work_id":null}"#,
         "watch the build · active"),
        ("work_stop", "{}", #"{"status":"invalid_work_id","hint":"Call muse.work_list, then muse.work_stop."}"#, "No background work has that ID"),
        ("subagent_spawn", "{}", #"{"status":"accepted","subagent_id":"subagent-1","agent_path":"main/beta/1","advisories":[{"code":"x"}]}"#,
         "Started main/beta/1"),
        ("subagent_status", "{}", #"{"status":"found","roster":[{"agent_path":"main/beta/1","state":"result_ready"}]}"#, "main/beta/1 · result ready"),
        ("subagent_read_result", "{}", #"{"status":"ready","subagent_id":"subagent-1","summary":"Two files.","evidence_refs":["/x"]}"#, "Two files."),
        ("subagent_wait", "{}", #"{"status":"timeout","summary":"Use subagent_cancel to stop it."}"#, "Still working when the wait ended"),
        ("read_skill", #"{"name":"bundled:plan"}"#,
         "<read-skill-result name=\"bundled:plan\" status=\"ok\">\n<metadata>\nnote: muse.request_user_input waits.\n</metadata>\n\n<skill-body id=\"bundled:plan\" skill-dir=\"/x\">\n# Plan\nWrite it down.\n</skill-body>\n</read-skill-result>",
         "# Plan\nWrite it down."),
        ("read_skill", #"{"name":"nope"}"#,
         "<read-skill-result name=\"nope\" status=\"error\">\n<metadata>\ncode: unknown-skill\nmessage: skill not found: nope\nhint: Stop and ask.\n</metadata>\n<matching-skills>\n<skill id=\"bundled:plan\" scope=\"bundled\"/>\n</matching-skills>\n</read-skill-result>",
         "skill not found: nope\nMatching skills: bundled:plan"),
    ]

    @Test(arguments: answers.indices)
    func anAnswerReadsTheSameLiveAndSaved(index: Int) throws {
        let (tool, args, output, shown) = Self.answers[index]
        let (live, saved) = try rows(["tool": tool, "args": args, "visibleOutput": output, "status": "completed"])
        #expect(live == shown)
        #expect(saved == shown)
        // A transcript from before the answers were read.
        let arguments = try #require(JSONSerialization.jsonObject(with: Data(args.utf8)) as? MuseFrame)
        #expect(try old(tool, arguments, output) == shown)
    }

    @Test func aFailureSaysItsReasonOnce() throws {
        let reason = "web_fetch failed: request failed: connection refused"
        let (live, saved) = try rows(["tool": "web_fetch", "visibleOutput": "tool failed: " + reason, "failureReason": reason, "status": "failed"])
        #expect(live == "request failed: connection refused")
        #expect(saved == live)
        #expect(try old("web_fetch", [:], "tool failed: \(reason)\n\(reason)", error: true) == live)
        let unknown = "tool unavailable: unknown tool `browser_open`. Session tool ids: muse.bash, muse.work_stop"
        #expect(try old("browser_open", [:], unknown, error: true) == "unknown tool `browser_open`.")
    }

    @Test(arguments: [("work_list", #"{"items":[{"surprise":1}]}"#), ("subagent_cancel", #"{"status":"new_state"}"#),
                      ("write_todos", "not JSON {"), ("read_skill", "plain words"), ("terminal_list", #"{"ok":true}"#)])
    func anUnknownShapeStaysAsItCame(tool: String, output: String) throws {
        let (live, saved) = try rows(["tool": tool, "visibleOutput": output, "status": "completed"])
        #expect(live == output)
        #expect(saved == output)
    }

    /// The words the thread's row carries as the call ends, and as the saved page gives it back.
    private func rows(_ item: MuseFrame) throws -> (String, String) {
        let fixture = MuseAdapterTests.Fixture()
        let bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        var item = item
        item["kind"] = "toolCall"
        item["itemId"] = "i"
        item["callId"] = "c"
        try bridge.event("item/completed", ["item": item])
        let ended = fixture.host.filter { $0["type"] as? String == "message_end" }.compactMap { $0["message"] as? MuseFrame }
        let page = try #require(bridge.history.page([:])["messages"] as? [MuseFrame])
        return (try words(ended), try words(page))
    }

    private func old(_ tool: String, _ args: MuseFrame, _ output: String, error: Bool = false) throws -> String {
        try words(MuseToolOutput.readable([
            ["role": "assistant", "content": [["type": "toolCall", "id": "c", "name": tool, "arguments": args] as MuseFrame]],
            ["role": "toolResult", "toolName": tool, "toolCallId": "c", "isError": error, "content": [["type": "text", "text": output]]],
        ]))
    }

    private func words(_ messages: [MuseFrame]) throws -> String {
        let result = try #require(messages.first { $0["role"] as? String == "toolResult" })
        return try #require((result["content"] as? [MuseFrame])?.first?["text"] as? String)
    }
}
