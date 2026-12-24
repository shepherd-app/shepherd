import Foundation

/// The words of Shepherd's own tools that have no line of their own kind (terminals, helpers, threads, Fleet, automations, apps,
/// designs, the web, questions): "Rendered A · phone", "Opened a terminal", "Searched the web for “x”". Every tool Shepherd gives an
/// agent reads as what it did, never "Used <tool>". Shared with the iOS client, which draws the same lines.
public enum NativeToolWords {
    struct Words {
        /// While it runs, once it ran, and when it failed; `subject` is the call's detail, nil when it has none.
        var running: (String?) -> String
        var done: (String?) -> String
        var failed: (String?) -> String
        /// More than one finished call of the tool: "Rendered 3 boards".
        var merged: (Int) -> String
    }

    static func words(_ name: String) -> Words? {
        table[name]
    }

    private static func q(_ subject: String?) -> String { subject.map { " “\($0)”" } ?? "" }
    private static func c(_ subject: String?) -> String { subject.map { ": \($0)" } ?? "" }
    private static func s(_ subject: String?) -> String { subject.map { " \($0)" } ?? "" }
    private static func board(_ subject: String?) -> String { subject.map { " " + nativeBoardName($0) } ?? " a board" }
    private static func times(_ verb: String) -> (Int) -> String { { "\(verb) \($0) times" } }

    private static func w(_ running: @escaping (String?) -> String, _ done: @escaping (String?) -> String,
                          _ failed: @escaping (String?) -> String, _ merged: @escaping (Int) -> String) -> Words {
        Words(running: running, done: done, failed: failed, merged: merged)
    }

    private static let table: [String: Words] = [
        "read_skill": w({ "Reading skill" + q($0) }, { "Read skill" + q($0) },
                        { _ in "Couldn’t read skill" }, { "Read \($0) skills" }),
        // Designs
        "board_render": w({ "Rendering" + board($0) }, { "Rendered" + board($0) }, { "Couldn’t render" + board($0) }, { "Rendered \($0) boards" }),
        "board_interact": w({ "Trying" + board($0) }, { "Tried" + board($0) }, { "Couldn’t try" + board($0) }, { "Tried \($0) boards" }),
        "design_export": w({ _ in "Exporting boards" }, { "Exported boards" + ($0.map { " as \($0)" } ?? "") }, { _ in "Export failed" }, times("Exported boards")),
        "design_list": w({ _ in "Listing designs" }, { _ in "Listed designs" }, { _ in "Couldn’t list designs" }, times("Listed designs")),
        "checkpoint_create": w({ "Saving checkpoint" + q($0) }, { "Saved checkpoint" + q($0) }, { "Couldn’t save checkpoint" + q($0) }, { "Saved \($0) checkpoints" }),
        "checkpoint_list": w({ _ in "Listing checkpoints" }, { _ in "Listed checkpoints" }, { _ in "Couldn’t list checkpoints" }, times("Listed checkpoints")),
        "checkpoint_restore": w({ "Restoring" + q($0) }, { "Restored checkpoint" + q($0) }, { "Couldn’t restore" + q($0) }, times("Restored checkpoints")),
        "comment_list": w({ _ in "Reading comments" }, { _ in "Read the comments" }, { _ in "Couldn’t read the comments" }, times("Read the comments")),
        "comment_reply": w({ _ in "Replying to a comment" }, { _ in "Replied to a comment" }, { _ in "Couldn’t reply" }, { "Replied to \($0) comments" }),
        "design_create": w({ "Creating the design" + q($0) }, { "Created the design" + q($0) }, { _ in "Couldn’t create the design" }, { "Created \($0) designs" }),
        "system_create": w({ "Creating the system" + s($0) }, { "Created the system" + s($0) }, { "Couldn’t create the system" + s($0) }, { "Created \($0) systems" }),
        "system_write": w({ "Writing the system" + s($0) }, { "Wrote the system" + s($0) }, { "Couldn’t write the system" + s($0) }, times("Wrote the system")),
        "design_show": w({ _ in "Showing a board" }, { _ in "Showed a board" }, { _ in "Couldn’t show the board" }, { "Showed \($0) boards" }),
        "design_note": w({ _ in "Leaving a note" }, { _ in "Left a note" }, { _ in "Couldn’t leave the note" }, { "Left \($0) notes" }),
        "markup_propose": w({ _ in "Proposing comments" }, { s in "Proposed" + (s.map { " \($0)" } ?? " comments") }, { _ in "Couldn’t propose comments" }, times("Proposed comments")),
        "boards_edit": w({ _ in "Editing boards" }, { _ in "Tried a batch edit" }, { _ in "Batch edit failed" }, times("Tried batch edits")),
        // Spaces
        "project_register": w({ "Adding the space" + s($0) }, { "Added the space" + s($0) }, { _ in "Couldn’t add the space" }, { "Added \($0) spaces" }),
        "project_add_child": w({ "Adding a child space" + s($0) }, { "Added a child space" + s($0) }, { _ in "Couldn’t add the child space" }, { "Added \($0) child spaces" }),
        "project_edit": w({ _ in "Editing a space" }, { _ in "Edited a space" }, { _ in "Couldn’t edit the space" }, { "Edited \($0) spaces" }),
        "project_delete": w({ _ in "Asking to remove a space" }, { _ in "Asked to remove a space" }, { _ in "Couldn’t ask to remove the space" }, { "Asked to remove \($0) spaces" }),
        "project_refresh": w({ _ in "Refreshing spaces" }, { _ in "Refreshed spaces" }, { _ in "Couldn’t refresh spaces" }, times("Refreshed spaces")),
        "project_plan": w({ _ in "Updating the plan" }, { _ in "Updated the plan" }, { _ in "Couldn’t update the plan" }, times("Updated the plan")),
        // Terminals and apps
        "terminal_open": w({ "Opening a terminal" + ($0.map { " for \($0)" } ?? "") }, { "Opened a terminal" + ($0.map { " for \($0)" } ?? "") },
                           { _ in "Couldn’t open a terminal" }, { "Opened \($0) terminals" }),
        "terminal_run": w({ "Running" + s($0) + " in a terminal" }, { "Ran" + s($0) + " in a terminal" }, { _ in "Couldn’t run in the terminal" },
                          { "Ran \($0) commands in terminals" }),
        "terminal_read": w({ _ in "Reading a terminal" }, { _ in "Read a terminal" }, { _ in "Couldn’t read the terminal" }, times("Read terminals")),
        "terminal_list": w({ _ in "Listing terminals" }, { _ in "Listed terminals" }, { _ in "Couldn’t list terminals" }, times("Listed terminals")),
        "terminal_focus": w({ _ in "Showing a terminal" }, { _ in "Showed you a terminal" }, { _ in "Couldn’t show the terminal" }, times("Showed you terminals")),
        "terminal_close": w({ _ in "Closing a terminal" }, { _ in "Closed a terminal" }, { _ in "Couldn’t close the terminal" }, { "Closed \($0) terminals" }),
        "app_list": w({ _ in "Listing apps" }, { _ in "Listed the space’s apps" }, { _ in "Couldn’t list apps" }, times("Listed apps")),
        "app_run": w({ "Starting" + ($0.map { " \($0)" } ?? " an app") }, { "Started" + ($0.map { " \($0)" } ?? " an app") },
                     { "Couldn’t start" + ($0.map { " \($0)" } ?? " the app") }, { "Started \($0) apps" }),
        "app_stop": w({ "Stopping" + ($0.map { " \($0)" } ?? " an app") }, { "Stopped" + ($0.map { " \($0)" } ?? " an app") },
                      { _ in "Couldn’t stop the app" }, { "Stopped \($0) apps" }),
        "app_save": w({ "Saving" + ($0.map { " \($0)" } ?? " an app") }, { "Saved" + ($0.map { " \($0)" } ?? " an app") },
                      { "Couldn’t save" + ($0.map { " \($0)" } ?? " the app") }, { "Saved \($0) apps" }),
        "app_remove": w({ "Removing" + ($0.map { " \($0)" } ?? " an app") }, { "Removed" + ($0.map { " \($0)" } ?? " an app") },
                        { "Couldn’t remove" + ($0.map { " \($0)" } ?? " the app") }, { "Removed \($0) apps" }),
        "app_logs": w({ _ in "Reading app logs" }, { s in "Read the logs" + (s.map { " of \($0)" } ?? "") }, { _ in "Couldn’t read the logs" }, times("Read app logs")),
        // Helpers and threads
        "shepherd_child_message": w({ "Messaging" + s($0) }, { "Messaged" + ($0.map { " \($0)" } ?? " a helper") }, { _ in "Couldn’t message the helper" }, { "Sent \($0) messages to helpers" }),
        "shepherd_child_result": w({ _ in "Reading a helper’s result" }, { s in "Read" + (s.map { " \($0)’s" } ?? " a helper’s") + " result" },
                                   { _ in "Couldn’t read the result" }, { "Read \($0) helper results" }),
        "shepherd_child_resume": w({ "Resuming" + s($0) }, { "Resumed" + ($0.map { " \($0)" } ?? " a helper") }, { _ in "Couldn’t resume the helper" }, { "Resumed \($0) helpers" }),
        "shepherd_child_cancel": w({ "Stopping" + s($0) }, { "Stopped" + ($0.map { " \($0)" } ?? " a helper") }, { _ in "Couldn’t stop the helper" }, { "Stopped \($0) helpers" }),
        "shepherd_child_wait": w({ _ in "Waiting for helpers" }, { _ in "Waited for helpers" }, { _ in "Waiting for helpers failed" }, times("Waited for helpers")),
        "shepherd_child_agents": w({ _ in "Listing helper profiles" }, { _ in "Listed helper profiles" }, { _ in "Couldn’t list profiles" }, times("Listed helper profiles")),
        "shepherd_workflow": w({ _ in "Running a workflow" }, { _ in "Ran a workflow" }, { _ in "Workflow failed" }, { "Ran \($0) workflows" }),
        "shepherd_parent_message": w({ _ in "Writing to the parent" }, { _ in "Wrote to the parent" }, { _ in "Couldn’t reach the parent" }, { "Wrote to the parent \($0) times" }),
        "agent_list": w({ _ in "Listing threads" }, { _ in "Listed threads" }, { _ in "Couldn’t list threads" }, times("Listed threads")),
        "agent_read": w({ _ in "Reading a thread" }, { _ in "Read a thread" }, { _ in "Couldn’t read the thread" }, { "Read \($0) threads" }),
        "agent_send": w({ _ in "Messaging a thread" }, { _ in "Messaged a thread" }, { _ in "Couldn’t message the thread" }, { "Messaged \($0) threads" }),
        "agent_steer": w({ _ in "Steering a thread" }, { _ in "Steered a thread" }, { _ in "Couldn’t steer the thread" }, { "Steered \($0) threads" }),
        "agent_spawn": w({ _ in "Starting a thread" }, { s in "Started a thread" + (s.map { " for “\($0)”" } ?? "") }, { _ in "Couldn’t start the thread" }, { "Started \($0) threads" }),
        "agent_wait": w({ _ in "Waiting for a thread" }, { _ in "Waited for a thread" }, { _ in "Waiting for the thread failed" }, times("Waited for threads")),
        "agent_interrupt": w({ _ in "Stopping a thread" }, { _ in "Stopped a thread" }, { _ in "Couldn’t stop the thread" }, { "Stopped \($0) threads" }),
        "agent_rename": w({ _ in "Renaming a thread" }, { s in "Renamed a thread" + (s.map { " to “\($0)”" } ?? "") }, { _ in "Couldn’t rename the thread" }, { "Renamed \($0) threads" }),
        "agent_group": w({ _ in "Grouping threads" }, { s in "Grouped threads" + (s.map { " as “\($0)”" } ?? "") }, { _ in "Couldn’t group the threads" }, { "Grouped threads \($0) times" }),
        "agent_move": w({ _ in "Moving a thread" }, { _ in "Moved a thread" }, { _ in "Couldn’t move the thread" }, { "Moved \($0) threads" }),
        "agent_delete": w({ _ in "Deleting a thread" }, { _ in "Deleted a thread" }, { _ in "Couldn’t delete the thread" }, { "Deleted \($0) threads" }),
        // Fleet
        "fleet_hosts": w({ _ in "Listing Macs" }, { _ in "Listed Fleet Macs" }, { _ in "Couldn’t list Macs" }, times("Listed Fleet Macs")),
        "fleet_dispatch": w({ _ in "Sending work to another Mac" }, { s in "Sent" + (s.map { " “\($0)”" } ?? " work") + " to another Mac" }, { _ in "Couldn’t send the work" },
                            { "Sent \($0) jobs to other Macs" }),
        "fleet_send": w({ _ in "Messaging another Mac" }, { _ in "Messaged another Mac" }, { _ in "Couldn’t reach the Mac" }, { "Sent \($0) messages to other Macs" }),
        "fleet_read": w({ _ in "Reading remote work" }, { _ in "Read remote work" }, { _ in "Couldn’t read the remote work" }, times("Read remote work")),
        "fleet_wait": w({ _ in "Waiting for another Mac" }, { _ in "Waited for another Mac" }, { _ in "Waiting for the Mac failed" }, times("Waited for other Macs")),
        "fleet_cancel": w({ _ in "Cancelling remote work" }, { _ in "Cancelled remote work" }, { _ in "Couldn’t cancel the remote work" }, { "Cancelled \($0) jobs" }),
        "fleet_close": w({ _ in "Closing remote work" }, { _ in "Closed remote work" }, { _ in "Couldn’t close the remote work" }, { "Closed \($0) jobs" }),
        // Automations, hooks, notices, questions
        "automation_list": w({ _ in "Listing loops" }, { _ in "Listed loops" }, { _ in "Couldn’t list loops" }, times("Listed loops")),
        "automation_create": w({ _ in "Creating a loop" }, { s in "Created" + (s.map { " “\($0)”" } ?? " a loop") }, { _ in "Couldn’t create the loop" }, { "Created \($0) loops" }),
        "automation_update": w({ _ in "Updating a loop" }, { _ in "Updated a loop" }, { _ in "Couldn’t update the loop" }, { "Updated \($0) loops" }),
        "automation_delete": w({ _ in "Deleting a loop" }, { _ in "Deleted a loop" }, { _ in "Couldn’t delete the loop" }, { "Deleted \($0) loops" }),
        "automation_start": w({ _ in "Starting a loop" }, { _ in "Started a loop" }, { _ in "Couldn’t start the loop" }, { "Started \($0) loops" }),
        "automation_stop": w({ _ in "Stopping a loop" }, { _ in "Stopped a loop" }, { _ in "Couldn’t stop the loop" }, { "Stopped \($0) loops" }),
        // Loops
        "loop_list": w({ _ in "Listing loops" }, { _ in "Listed loops" }, { _ in "Couldn’t list loops" }, times("Listed loops")),
        "loop_read": w({ _ in "Reading a loop" }, { _ in "Read a loop" }, { _ in "Couldn’t read the loop" }, { "Read \($0) loops" }),
        "loop_signal": w({ _ in "Signaling a loop" }, { _ in "Signaled a loop" }, { _ in "Couldn’t signal the loop" }, { "Sent \($0) signals to loops" }),
        "loop_create": w({ _ in "Creating a loop" }, { s in "Created" + (s.map { " “\($0)”" } ?? " a loop") }, { _ in "Couldn’t create the loop" }, { "Created \($0) loops" }),
        "loop_update": w({ _ in "Updating a loop" }, { _ in "Updated a loop" }, { _ in "Couldn’t update the loop" }, { "Updated \($0) loops" }),
        "loop_delete": w({ _ in "Deleting a loop" }, { _ in "Deleted a loop" }, { _ in "Couldn’t delete the loop" }, { "Deleted \($0) loops" }),
        "loop_start": w({ _ in "Starting a loop" }, { _ in "Started a loop" }, { _ in "Couldn’t start the loop" }, { "Started \($0) loops" }),
        "loop_stop": w({ _ in "Stopping a loop" }, { _ in "Stopped a loop" }, { _ in "Couldn’t stop the loop" }, { "Stopped \($0) loops" }),
        "loop_pause": w({ _ in "Pausing a loop" }, { _ in "Paused a loop" }, { _ in "Couldn’t pause the loop" }, { "Paused \($0) loops" }),
        "loop_resume": w({ _ in "Resuming a loop" }, { _ in "Resumed a loop" }, { _ in "Couldn’t resume the loop" }, { "Resumed \($0) loops" }),
        "loop_pick": w({ _ in "Picking an option" }, { _ in "Picked an option" }, { _ in "Couldn’t pick the option" }, { "Picked \($0) options" }),
        "loop_suggest": w({ _ in "Reporting suggestions" }, { _ in "Reported suggestions" }, { _ in "Couldn’t report the suggestions" }, times("Reported suggestions")),
        "loop_options": w({ _ in "Reporting options" }, { _ in "Reported options" }, { _ in "Couldn’t report the options" }, times("Reported options")),
        "loop_reflect": w({ _ in "Writing the lesson" }, { _ in "Wrote the lesson" }, { _ in "Couldn’t write the lesson" }, times("Wrote the lesson")),
        "loop_metric": w({ _ in "Reporting the metric" }, { _ in "Reported the metric" }, { _ in "Couldn’t report the metric" }, times("Reported the metric")),
        "loop_note": w({ _ in "Noting in the journal" }, { _ in "Noted in the loop’s journal" }, { _ in "Couldn’t add the note" }, { "Added \($0) notes to the journal" }),
        "hook_propose": w({ _ in "Proposing a hook" }, { _ in "Proposed a hook" }, { _ in "Couldn’t propose the hook" }, { "Proposed \($0) hooks" }),
        "notify": w({ _ in "Notifying you" }, { s in "Notified you" + (s.map { ": “\($0)”" } ?? "") }, { _ in "Couldn’t notify you" }, { "Notified you \($0) times" }),
        "ask_user": w({ _ in "Waiting for your answer" }, { _ in "Asked you" }, { _ in "Couldn’t ask you" }, { "Asked you \($0) questions" }),
        "suggest_instruction": w({ _ in "Suggesting an instruction" }, { _ in "Suggested an instruction" }, { _ in "Couldn’t suggest the instruction" }, { "Suggested \($0) instructions" }),
        "review_diff": w({ _ in "Readying a review" }, { _ in "Readied the review in Changes" }, { _ in "Couldn’t ready the review" }, times("Readied reviews")),
        "goal_finish": w({ _ in "Finishing the goal" }, { _ in "Finished the goal" }, { _ in "Couldn’t finish the goal" }, times("Finished goals")),
        "goal_rest": w({ _ in "Resting" }, { _ in "Rested" }, { _ in "Couldn’t rest" }, times("Rested")),
        "propose_title": w({ _ in "Naming the thread" }, { s in "Named the thread" + (s.map { " “\($0)”" } ?? "") }, { _ in "Couldn’t name the thread" }, times("Named the thread")),
        "compact": w({ _ in "Compacting context" }, { _ in "Compacted context" }, { _ in "Compaction failed" }, times("Compacted context")),
        // Muse Code's own tools that are like none of Pi's
        "watch": w({ "Watching" + c($0) }, { "Watched" + c($0) }, { "Watch failed" + c($0) }, { "Watched \($0) things" }),
        "work_list": w({ _ in "Listing background work" }, { _ in "Listed background work" }, { _ in "Couldn’t list background work" }, times("Listed background work")),
        "work_stop": w({ _ in "Stopping background work" }, { _ in "Stopped background work" }, { _ in "Couldn’t stop the background work" }, times("Stopped background work")),
        "bash_input": w({ "Sending" + (q($0).isEmpty ? " input" : q($0)) + " to a command" }, { "Sent" + (q($0).isEmpty ? " input" : q($0)) + " to a command" },
                        { _ in "Couldn’t send input to the command" }, { "Sent input to commands \($0) times" }),
        "read_memory": w({ "Reading memory" + s($0) }, { "Read memory" + s($0) }, { "Couldn’t read memory" + s($0) }, { "Read \($0) memories" }),
        "add_memory": w({ "Saving memory" + s($0) }, { "Saved memory" + s($0) }, { "Couldn’t save memory" + s($0) }, { "Saved \($0) memories" }),
        "edit_memory": w({ "Updating memory" + s($0) }, { "Updated memory" + s($0) }, { "Couldn’t update memory" + s($0) }, { "Updated \($0) memories" }),
        "write_todos": w({ _ in "Updating the to-do list" }, { _ in "Updated the to-do list" }, { _ in "Couldn’t update the to-do list" }, times("Updated the to-do list")),
        "report_progress": w({ _ in "Reporting progress" }, { _ in "Reported progress" }, { _ in "Couldn’t report progress" }, times("Reported progress")),
        "get_goal": w({ _ in "Reading the goal" }, { _ in "Read the goal" }, { _ in "Couldn’t read the goal" }, times("Read the goal")),
        "create_goal": w({ "Setting the goal" + q($0) }, { "Set the goal" + q($0) }, { _ in "Couldn’t set the goal" }, { "Set \($0) goals" }),
        "update_goal": w({ _ in "Updating the goal" }, { _ in "Updated the goal" }, { _ in "Couldn’t update the goal" }, times("Updated the goal")),
        "cron_create": w({ "Scheduling a prompt" + q($0) }, { "Scheduled a prompt" + q($0) }, { _ in "Couldn’t schedule the prompt" }, { "Scheduled \($0) prompts" }),
        "cron_delete": w({ _ in "Removing a scheduled prompt" }, { _ in "Removed a scheduled prompt" }, { _ in "Couldn’t remove the scheduled prompt" },
                         { "Removed \($0) scheduled prompts" }),
        "cron_list": w({ _ in "Listing scheduled prompts" }, { _ in "Listed scheduled prompts" }, { _ in "Couldn’t list scheduled prompts" },
                       times("Listed scheduled prompts")),
        "snooze_reminder": w({ _ in "Snoozing a reminder" }, { _ in "Snoozed a reminder" }, { _ in "Couldn’t snooze the reminder" }, { "Snoozed \($0) reminders" }),
        "nothing_to_do": w({ _ in "Checking for work" }, { _ in "Found nothing to do" }, { _ in "Couldn’t check for work" }, times("Found nothing to do")),
        "workflow": w({ "Running a workflow" + q($0) }, { "Ran a workflow" + q($0) }, { _ in "Workflow failed" }, { "Ran \($0) workflows" }),
        "subagent_spawn": w({ "Starting a subagent" + q($0) }, { "Started a subagent" + q($0) }, { _ in "Couldn’t start the subagent" }, { "Started \($0) subagents" }),
        "subagent_status": w({ _ in "Checking on subagents" }, { _ in "Checked on subagents" }, { _ in "Couldn’t check on subagents" }, times("Checked on subagents")),
        "subagent_send_message": w({ _ in "Messaging a subagent" }, { _ in "Messaged a subagent" }, { _ in "Couldn’t message the subagent" },
                                   { "Sent \($0) messages to subagents" }),
        "subagent_wait": w({ _ in "Waiting for a subagent" }, { _ in "Waited for a subagent" }, { _ in "Waiting for the subagent failed" }, times("Waited for subagents")),
        "subagent_read_result": w({ _ in "Reading a subagent’s result" }, { _ in "Read a subagent’s result" }, { _ in "Couldn’t read the result" },
                                  { "Read \($0) subagent results" }),
        "subagent_cancel": w({ _ in "Stopping a subagent" }, { _ in "Stopped a subagent" }, { _ in "Couldn’t stop the subagent" }, { "Stopped \($0) subagents" }),
        "codemode": w({ _ in "Running a script" }, { _ in "Ran a script" }, { _ in "Script failed" }, { "Ran \($0) scripts" }),
        // The web
        "WebSearch": w({ "Searching the web" + ($0.map { " for “\($0)”" } ?? "") }, { "Searched the web" + ($0.map { " for “\($0)”" } ?? "") },
                       { _ in "Web search failed" }, { "Searched the web \($0) times" }),
        "web_search": w({ "Searching the web" + ($0.map { " for “\($0)”" } ?? "") }, { "Searched the web" + ($0.map { " for “\($0)”" } ?? "") },
                        { _ in "Web search failed" }, { "Searched the web \($0) times" }),
        "WebFetch": w({ "Reading" + ($0.map { " \($0)" } ?? " a page") }, { "Read" + ($0.map { " \($0)" } ?? " a page") },
                      { "Couldn’t read" + ($0.map { " \($0)" } ?? " the page") }, { "Read \($0) pages" }),
        "web_fetch": w({ "Reading" + ($0.map { " \($0)" } ?? " a page") }, { "Read" + ($0.map { " \($0)" } ?? " a page") },
                       { "Couldn’t read" + ($0.map { " \($0)" } ?? " the page") }, { "Read \($0) pages" }),
    ]

    /// The subject a tool's line names, from its arguments: a board, a terminal's command, a helper, a query, a page's host.
    static func subject(_ name: String, _ args: [String: Any]?) -> String? {
        func string(_ key: String) -> String? {
            (args?[key] as? String).flatMap { $0.split(whereSeparator: \.isNewline).first.map(String.init) }.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
        }
        switch name {
        case "board_render", "board_interact": return string("path")
        case "watch": return string("description") ?? string("command")
        case "bash_input": return string("chars")
        case "read_memory", "add_memory", "edit_memory": return string("path").map { ($0 as NSString).lastPathComponent }
        case "create_goal": return string("objective")
        case "cron_create": return string("prompt")
        case "workflow": return string("name") ?? string("title")
        case "subagent_spawn": return string("task_name") ?? string("role")
        case "design_export": return string("format")
        case "checkpoint_create", "checkpoint_restore": return string("name")
        case "design_create": return string("name")
        case "system_write", "system_create": return string("namespace")
        case "project_register", "project_add_child": return string("name")
        case "terminal_open": return string("command")
        case "terminal_run": return string("text")
        case "app_run", "app_stop", "app_logs", "app_save", "app_remove": return string("name") ?? string("app") ?? string("id")
        case "shepherd_child_message", "shepherd_child_result", "shepherd_child_resume", "shepherd_child_cancel": return string("id")
        case "agent_spawn": return string("prompt").map { String($0.prefix(60)) }
        case "agent_rename": return string("title") ?? string("name")
        case "agent_group": return string("name")
        case "fleet_dispatch": return string("title")
        case "automation_create", "loop_create": return string("name") ?? string("title")
        case "notify": return string("title")
        case "propose_title": return string("title")
        case "markup_propose": return (args?["proposals"] as? [Any]).map { nativeCount($0.count, "comment") }
        case "WebSearch", "web_search": return string("query")
        case "WebFetch", "web_fetch": return string("url").flatMap { URL(string: $0)?.host }.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        default: return nil
        }
    }

    /// A tool with no words of its own, as words: `fleet_status` reads "fleet status".
    static func spoken(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ")
    }
}
