import Foundation

/// Shepherd's tools as a harness other than pi is offered them (`ShepherdToolServer`). Each says what its extension
/// says and asks the host what its extension asks, so a thread reads the same words on either harness.
public enum ShepherdTools {
    /// The tools this process's thread is offered, as its environment says (`available(environment:)`).
    public static var all: [ShepherdTool] { available(environment: ProcessInfo.processInfo.environment) }

    /// The tools a thread with this environment gets, as the extensions register them: the terminal tools and notify always,
    /// the rest unless the thread is a watch agent (`SHEPHERD_AUTOMATION=1`), and a loop step's own tools for its step. After
    /// those come the tools of the extensions that an environment variable switches on: review, the thread's instruction
    /// suggestions, designs, design references, the browser, computer use, a Project's and an Orchestrator's. Where pi loads an
    /// extension for the path in a variable (`SHEPHERD_EXT_BROWSER`), any value is on.
    /// The extension's namespace entries (`shepherd_agents` and the like) only group tools for pi's deferred loading and
    /// are no tools, so none is offered here.
    ///
    /// `computerUseTools` is the driver's own list of its tools; left out, it is read from the driver when computer use is on.
    public static func available(environment: [String: String], computerUseTools: [[String: Any]]? = nil) -> [ShepherdTool] {
        let context = Context(environment: environment)
        // A Project's coordinator works through its Project's typed tools alone, as pi's extension leaves it (`setActiveTools`).
        if context.projectCoordinator, !context.projectID.isEmpty { return projectContext(context) }
        let panes = environment["SHEPHERD_PANES"] == "0" ? [] :
            terminals + [notify] + apps(context) + projects(context) + agents(context) + fleet(context) + automations(context) + loops(context)
        let reviews = environment["SHEPHERD_REVIEW"] == "0" ? [] : review(context)
        let setup = !context.automation && !context.child && context.designID.isEmpty
            && !context.projectCoordinator && !context.orchestrator ? [mcpSetup] : []
        let all = panes + reviews + suggestions(context) + setup + design(context) + designReferences(context) + browser(context)
            + computerUse(context, driverTools: computerUseTools) + projectContext(context) + orchestrator(context)
        // A Project's worker reports extra work to its coordinator: peer threads and schedules would outlive the Project's pause
        // and cancel, so they aren't offered (and the host refuses them), as pi's extension blocks them.
        guard !context.projectID.isEmpty else { return all }
        let peers: Set<String> = ["shepherd_schedule", "agent_spawn", "agent_send", "agent_steer", "agent_interrupt"]
        return all.filter { !peers.contains($0.name) }
    }

    private static let terminalID = #""terminalID":{"type":"string","description":"Terminal id from terminal_open or terminal_list"}"#

    /// `id  cwd  [focused, no process]`, as `terminal_list` prints a terminal.
    private static func describe(_ terminal: [String: Any]) -> String {
        var tags: [String] = []
        if terminal["isFocused"] as? Bool == true { tags.append("focused") }
        if terminal["isAlive"] as? Bool != true { tags.append("no process") }
        return "\(terminal["id"] as? String ?? "")  \(terminal["cwd"] as? String ?? "")" + (tags.isEmpty ? "" : "  [\(tags.joined(separator: ", "))]")
    }

    // A terminal is a tab under the agent's thread, named by an opaque terminal id. The thread itself is never one:
    // it is left out of the list, and Shepherd refuses it everywhere else. (`shepherd-panes.ts`.)
    static let terminals: [ShepherdTool] = [
        ShepherdTool(
            name: "terminal_list",
            description: "List the terminals under your Shepherd thread: each terminal's id, working directory, and "
                + "whether it is focused or has a running process.",
            parameters: #"{"type":"object","properties":{}}"#
        ) { _, host in
            let panes = try host.request(["type": "listPanes"])["panes"] as? [[String: Any]] ?? []
            let terminals = panes.filter { $0["isAgentPane"] as? Bool != true }
            return terminals.isEmpty ? "no terminals" : terminals.map(describe).joined(separator: "\n")
        },
        ShepherdTool(
            name: "terminal_open",
            description: "Open a new terminal under your Shepherd thread, as a tab of its own, without changing the "
                + "user's focus, and optionally run a command in it. Returns the new terminal's id for "
                + "terminal_run, terminal_read, terminal_focus, and terminal_close. "
                + "Use it for long-running processes the user should see (dev servers, log tails, test watchers), "
                + "and a shell command for one-off commands whose output you just need to read.",
            parameters: #"{"type":"object","properties":{"command":{"type":"string","description":"Shell command to run in the new terminal once it starts"},"cwd":{"type":"string","description":"Working directory; defaults to your thread's directory"}}}"#
        ) { arguments, host in
            var payload: [String: Any] = ["type": "openPane"]
            let command = arguments["command"] as? String
            if let command { payload["command"] = command }
            if let cwd = arguments["cwd"] as? String { payload["cwd"] = cwd }
            guard let terminal = try host.request(payload)["pane"] as? [String: Any] else { return "terminal opened" }
            return "opened terminal \(terminal["id"] as? String ?? "") in \(terminal["cwd"] as? String ?? "")"
                + (command.map { "\nrunning: \($0)" } ?? "")
                + (terminal["isAlive"] as? Bool == true ? "" : "\nwarning: the terminal has no running process yet")
        },
        ShepherdTool(
            name: "terminal_run",
            description: "Type text into one of your terminals. By default it is submitted as a command (newline "
                + "appended); pass submit:false to type without running, e.g. to answer a prompt.",
            parameters: #"{"type":"object","properties":{\#(terminalID),"text":{"type":"string","description":"Text to type into the terminal"},"submit":{"type":"boolean","description":"Append a newline so the text runs (default true)"}},"required":["terminalID","text"]}"#
        ) { arguments, host in
            let id = try string(arguments, "terminalID")
            guard let text = arguments["text"] as? String else { throw ToolFailure("text is required.") }
            _ = try host.request(["type": "sendPaneInput", "paneID": id, "text": text, "submit": arguments["submit"] as? Bool != false])
            return "sent to terminal \(id)"
        },
        ShepherdTool(
            name: "terminal_read",
            description: "Read what is currently on a terminal's screen, as plain text lines. This is the visible "
                + "screen rather than full scrollback, so read soon after running something.",
            parameters: #"{"type":"object","properties":{\#(terminalID)},"required":["terminalID"]}"#
        ) { arguments, host in
            let lines = try host.request(["type": "readPane", "paneID": try string(arguments, "terminalID")])["lines"] as? [String] ?? []
            return lines.isEmpty ? "(terminal is empty)" : lines.joined(separator: "\n")
        },
        ShepherdTool(
            name: "terminal_focus",
            description: "Show a terminal in the Shepherd window and move the user's keyboard there. "
                + "Use it sparingly: it moves the user's keyboard focus away from what they were doing.",
            parameters: #"{"type":"object","properties":{\#(terminalID)},"required":["terminalID"]}"#
        ) { arguments, host in
            let id = try string(arguments, "terminalID")
            _ = try host.request(["type": "focusPane", "paneID": id])
            return "focused terminal \(id)"
        },
        ShepherdTool(
            name: "terminal_close",
            description: "Close one of your terminals, terminating its process. Closing the last one hides the terminal area.",
            parameters: #"{"type":"object","properties":{\#(terminalID)},"required":["terminalID"]}"#
        ) { arguments, host in
            let id = try string(arguments, "terminalID")
            _ = try host.request(["type": "closePane", "paneID": id])
            return "closed terminal \(id)"
        },
    ]

    static let notify = ShepherdTool(
        name: "notify",
        description: "Send the user a system notification through Shepherd. Use when something they asked to "
            + "be told about has happened: a condition met, a watched process finished, a result ready.",
        parameters: #"{"type":"object","properties":{"title":{"type":"string","description":"Notification title"},"body":{"type":"string","description":"Notification body text"}},"required":["title"]}"#
    ) { arguments, host in
        let title = try string(arguments, "title")
        // Fire-and-forget: no reply from Shepherd, like status reports.
        host.post(["type": "notify", "title": title, "body": arguments["body"] as? String ?? ""])
        return "notified: \(title)"
    }
}
