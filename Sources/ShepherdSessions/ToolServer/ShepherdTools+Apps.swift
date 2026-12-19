import Foundation

extension ShepherdTools {
    // The space's apps (Settings › Apps): Shepherd runs them in the background. Run and stop need the user's per-app
    // "Agents can start it"; list and logs read any app of the space. An app an agent saves lets agents start, change and
    // remove it; the user's own apps agents never change. (`shepherd-panes.ts`.)
    static func apps(_ context: Context) -> [ShepherdTool] {
        guard !context.automation else { return [] }
        let appName = Schema.string("The app's name, from app_list")
        let byName = Schema.object([("name", appName)], required: ["name"])

        @Sendable func app(_ action: String, _ host: HostSocket, name: String? = nil, lines: Int? = nil, edit: [String: Any]? = nil) throws -> String {
            replyText(try host.request(payload("app", ["action": action, "name": name, "lines": lines, "appEdit": edit])))
        }

        return [
            ShepherdTool(
                name: "app_list",
                description: "List this space's apps (Settings › Apps): state, port, command, and whether you may run it.",
                parameters: Schema.object([])
            ) { _, host in try app("list", host) },
            ShepherdTool(
                name: "app_run",
                description: "Start one of the space's apps in the background, if the user lets agents start it.",
                parameters: byName
            ) { arguments, host in try app("run", host, name: try string(arguments, "name")) },
            ShepherdTool(
                name: "app_stop",
                description: "Stop a running app of the space, if the user lets agents start it.",
                parameters: byName
            ) { arguments, host in try app("stop", host, name: try string(arguments, "name")) },
            ShepherdTool(
                name: "app_logs",
                description: "The last lines an app printed (default 40, at most 400), and its state.",
                parameters: Schema.object([("name", appName),
                                           ("lines", Schema.integer("How many lines", minimum: 1, maximum: 400))], required: ["name"])
            ) { arguments, host in
                try app("logs", host, name: try string(arguments, "name"), lines: try optionalInteger(arguments, "lines", in: 1...400))
            },
            ShepherdTool(
                name: "app_save",
                description: "Add an app to this space (saved in its .shepherd/apps.json, where Settings › Apps keeps them), or change one an agent added. "
                    + "You can then start it with app_run. Fields you leave out keep their value; a new app needs a command. "
                    + "The user's own apps can't be changed.",
                parameters: Schema.object([
                    ("name", Schema.string("The app's name: an existing app to change, or a new one")),
                    ("rename", Schema.string("A new name for it")),
                    ("command", Schema.string("The shell command it runs, e.g. pnpm dev")),
                    ("folder", Schema.string("Where it runs, relative to the space's folder; empty for the folder itself")),
                    ("opens", Schema.words(["browser", "terminal", "window"],
                                           "browser: opens address in the thread's Browser once it answers; terminal: output only; window: opens its own window. "
                                           + "A new app with an address defaults to browser, else terminal.")),
                    ("address", Schema.string("The http(s) page a browser app serves, e.g. http://localhost:3000")),
                    ("quickAction", Schema.boolean("Show a Run button for it in the thread header")),
                ], required: ["name"])
            ) { arguments, host in
                let edit: [String: Any?] = [
                    "rename": try optionalString(arguments, "rename"),
                    "command": try optionalString(arguments, "command"),
                    "folder": try optionalString(arguments, "folder"),
                    "opens": try optionalWord(arguments, "opens", in: ["browser", "terminal", "window"]),
                    "address": try optionalString(arguments, "address"),
                    "quickAction": try optionalBool(arguments, "quickAction"),
                ]
                return try app("save", host, name: try string(arguments, "name"), edit: edit.compactMapValues { $0 })
            },
            ShepherdTool(
                name: "app_remove",
                description: "Remove an app an agent added to this space. Stop it first if it is running.",
                parameters: byName
            ) { arguments, host in try app("remove", host, name: try string(arguments, "name")) },
        ]
    }
}
