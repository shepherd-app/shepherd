import Foundation
import Testing
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions

/// Muse Code's calls read in the thread as the same work does with Pi: no row names a tool.
@Suite("Muse Code rows")
struct MuseRowTests {
    private func call(_ tool: String, _ args: MuseFrame, output: String = "", status: String = "complete") throws -> NativeActivityCall {
        let name = MuseCall.name(tool, args)
        let data = try JSONSerialization.data(withJSONObject: MuseCall.arguments(tool, args))
        var message = NativeThreadMessage(entryID: tool, role: "toolResult",
                                          blocks: [.init(kind: .text, text: MuseCall.result(tool, output))])
        message.toolName = name
        message.toolCallID = tool
        message.argumentsText = String(decoding: data, as: UTF8.self)
        message.status = status
        return NativeActivityCall(message)
    }

    /// Every tool Muse Code 1.5.5 offers its model, and two of Shepherd's as it names them.
    @Test(arguments: ["read_file", "search", "write_file", "edit_file", "read_memory", "add_memory", "edit_memory", "work_stop",
                      "work_list", "web_fetch", "web_search", "bash", "bash_input", "monitor", "nothing_to_do", "cron_create",
                      "cron_delete", "cron_list", "get_goal", "create_goal", "update_goal", "report_progress", "read_skill",
                      "tool_search", "snooze_reminder", "write_todos", "workflow", "subagent_spawn", "subagent_status",
                      "subagent_send_message", "subagent_wait", "subagent_read_result", "subagent_cancel",
                      "mcp__shepherd__browser_open", "mcp__shepherd__terminal_open"])
    func noRowNamesItsTool(tool: String) throws {
        for status in ["running", "complete", "aborted"] {
            let burst = nativeActivityBurst([try call(tool, [:], status: status)])
            #expect(!burst.label.contains("_") && !burst.label.hasPrefix("Used ") && burst.label.lowercased() != tool, "\(burst.label)")
        }
    }

    @Test func filesAndSearchesReadAsPis() throws {
        let edit = try call("edit_file", ["path": "/tmp/crate.txt", "find": "two", "replace": "2\n2b"])
        #expect((edit.name, edit.added, edit.removed, edit.path) == ("edit", 2, 1, "/tmp/crate.txt"))
        let many = try call("edit_file", ["path": "crate.txt", "edits": [["find": "a", "replace": "b"], ["find": "c", "replace": "d"]]])
        #expect((many.added, many.removed) == (2, 2))
        let search = try call("search", ["pattern": "two", "paths": ["Sources"]], output: "crate.txt:2:two")
        #expect((search.detail, search.stat) == ("\"two\" in Sources", "1 match"))
        #expect(try call("search", ["pattern": "zz"], output: #"[search: no matches; searched 2 files; mode:"literal"]"#).stat == "0 matches")
        let read = try call("read_file", ["path": "crate.txt"], output: "Read text file `crate.txt`.\n1|one\n2|two")
        #expect((read.name, read.stat) == ("read", "2 lines"))
        #expect(nativeActivityBurst([edit, search]).label == "Edited crate.txt")
    }

    @Test func aWatchReadsAsRunningFinishedOrStoppedByItsDescription() throws {
        let args: MuseFrame = ["command": "sleep 60", "description": "watch the queue"]
        let running = nativeActivityBurst([try call("monitor", args, status: "running")])
        #expect((running.label, running.meta) == ("Watching: watch the queue", ""))
        #expect(nativeActivityBurst([try call("monitor", args)]).label == "Watched: watch the queue")
        let stopped = nativeActivityBurst([try call("monitor", args, status: "aborted")])
        #expect(stopped.label == "Watch stopped")
        #expect(stopped.meta.hasPrefix("watch the queue"))
    }

    @Test func aTranscriptSavedWithMuseNamesIsReadTheSameWay() throws {
        let saved: MuseFrame = ["role": "assistant", "content": [["type": "toolCall", "id": "c", "name": "edit_file",
                                                                 "arguments": ["path": "a", "find": "x", "replace": "y"] as MuseFrame] as MuseFrame]]
        let block = try #require((MuseCall.readable(saved)["content"] as? [MuseFrame])?.first)
        #expect(block["name"] as? String == "edit")
        #expect((block["arguments"] as? MuseFrame)?["oldText"] as? String == "x")
        #expect(MuseCall.readable(["role": "toolResult", "toolName": "search"])["toolName"] as? String == "grep")
    }
}
