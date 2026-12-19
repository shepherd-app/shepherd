import Foundation

extension ShepherdTools {
    // Project history is not sidebar registration. These requests go through the live app. (`shepherd-panes.ts`.)
    static func projects(_ context: Context) -> [ShepherdTool] {
        guard !context.automation else { return [] }
        let displayName = "Display name, 1–256 characters, no control characters"
        let projectID = Schema.string("Registered local space's id (its space.id)")

        /// The registration the host answers with: `{space, created}`, in that order, as the extension prints it.
        @Sendable func registration(_ reply: [String: Any]) -> String {
            let fields = [("space", reply["space"]), ("created", reply["created"])].compactMap { name, value in
                value.map { "\(Schema.quote(name)):\(jsonText($0))" }
            }
            return "{" + fields.joined(separator: ",") + "}"
        }

        return [
            ShepherdTool(
                name: "project_register",
                description: "Register an existing local directory in Shepherd's live sidebar with a display name, when requested by the user. "
                    + "Adding a space trusts its configuration, including executable extensions, MCP commands and configured packages. "
                    + "Does not create project files, start threads, or select a space. Absolute paths and ~/ paths are accepted. "
                    + "Duplicate canonical paths return the existing registration unchanged. Returns JSON {space, created}; space contains the canonical id, name and path. "
                    + "Preserve folder-name spelling for name unless the user explicitly requests a different display name. "
                    + "A successful reply follows live UI adoption. Requires a Shepherd build with space tools.",
                parameters: Schema.object([
                    ("path", Schema.string("Existing readable directory on this Mac, absolute or ~/")),
                    ("name", Schema.string(displayName)),
                ], required: ["path", "name"])
            ) { arguments, host in
                registration(try host.request(payload("registerProject", ["path": try text(arguments, "path"), "name": try text(arguments, "name")])))
            },
            ShepherdTool(
                name: "project_add_child",
                description: "When requested by the user, create an empty direct child folder or register an existing descendant of a local parent space. "
                    + "Set create:true to create a folder if missing, false to require an existing folder. "
                    + "A unique existing capitalization match is reused with its actual folder spelling. Canonical paths must stay inside parentPath. "
                    + "Never overwrites a folder or link, initializes Git, or starts a thread. Returns JSON {space, created}; created means a new registration. "
                    + "Creation errors leave existing files untouched. If registration fails after creation, the folder remains; retry with create:false. "
                    + "Requires a Shepherd build with child space tools.",
                parameters: Schema.object([
                    ("parentPath", Schema.string("Existing parent space directory, absolute or ~/")),
                    ("path", Schema.string("Child directory, absolute or ~/; creation must be directly inside parentPath")),
                    ("name", Schema.string(displayName)),
                    ("create", Schema.boolean("true: create a new empty folder; false: register an existing folder")),
                ], required: ["parentPath", "path", "name", "create"])
            ) { arguments, host in
                guard let create = try optionalBool(arguments, "create") else { throw ToolFailure("create is required.") }
                return registration(try host.request(payload("addChildProject", [
                    "parentPath": try text(arguments, "parentPath"), "path": try text(arguments, "path"),
                    "name": try text(arguments, "name"), "create": create,
                ])))
            },
            ShepherdTool(
                name: "project_edit",
                description: "Edit a local registered space's display name or parent without changing folders. "
                    + "projectID comes from registration results; sending only projectID inspects the registration or returns no_such_project. "
                    + "Omit parentProjectID to preserve organization; empty string makes it top-level. "
                    + "Only when the user explicitly requests a physical move/copy, set folderAction and destinationPath. "
                    + "Both refuse spaces in use, linked worktrees, and existing destinations. "
                    + "Copy keeps the source and its registrations, then registers the copied root with a new ID and created:true. "
                    + "Move requires the same filesystem; related empty space registrations follow the moved folder. "
                    + "Returns JSON {space,created} after live UI adoption. Failures describe any remaining folder effects; do not blindly retry.",
                parameters: Schema.object([
                    ("projectID", projectID),
                    ("name", Schema.string("New display name; does not rename the directory")),
                    ("parentProjectID", Schema.string("New parent's space ID, or empty string for top-level; omit to preserve")),
                    ("folderAction", Schema.words(["none", "move", "copy"], "Defaults to none. move/copy require an explicit user request.")),
                    ("destinationPath", Schema.string("Unused absolute destination folder, required only for explicit move/copy")),
                ], required: ["projectID"])
            ) { arguments, host in
                let edit: [String: Any?] = [
                    "name": try optionalString(arguments, "name"),
                    "parentProjectID": try optionalString(arguments, "parentProjectID"),
                    "folderAction": try optionalWord(arguments, "folderAction", in: ["none", "move", "copy"]) ?? "none",
                    "destinationPath": try optionalString(arguments, "destinationPath"),
                ]
                return registration(try host.request(
                    payload("editProject", ["projectID": try text(arguments, "projectID"), "request": edit.compactMapValues { $0 }]),
                    timeout: HostSocket.peerTimeout))
            },
            ShepherdTool(
                name: "project_delete",
                description: "Ask Shepherd to show its Remove space confirmation for a local registration, only when the user requests removal. "
                    + "Does not delete a folder or bypass confirmation. "
                    + "Confirming stops that space's agents and removes its registration; child spaces, folders, files and saved conversations remain. "
                    + "Returns JSON {projectID,status:'confirmation_required'} when the dialog is requested, NOT proof that the space was removed. "
                    + "The user may cancel.",
                parameters: Schema.object([("projectID", projectID)], required: ["projectID"])
            ) { arguments, host in
                let id = try text(arguments, "projectID")
                _ = try host.request(payload("deleteProject", ["projectID": id]))
                return jsonText(["projectID": id, "status": "confirmation_required"])
            },
            ShepherdTool(
                name: "project_refresh",
                description: "Refresh Shepherd's live sidebar from registered spaces and reload the Spaces settings list without restarting. "
                    + "Does not import cached projects.json entries into the sidebar, reload state.json, discard editor drafts, select spaces, or register directories. "
                    + "Returns JSON {refreshed:true} after UI adoption and list reload. Requires a Shepherd build with space tools.",
                parameters: Schema.object([])
            ) { _, host in
                _ = try host.request(payload("refreshProjects"))
                return jsonText(["refreshed": true])
            },
        ]
    }
}
