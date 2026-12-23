import Foundation

extension ShepherdTools {
    // A diff review readied in the side pane's Changes tab: the user opens it, and their review arrives later as an
    // ordinary message, so the tool does not wait for it. (`shepherd-review.ts`.) pi loads the extension when Settings
    // turns reviews on, for a thread that is neither a design's agent nor a Project's coordinator (`wantsReview`); the
    // setting is no environment variable, so the tool is offered to every other thread.
    static func review(_ context: Context) -> [ShepherdTool] {
        guard context.designID.isEmpty, !context.projectCoordinator else { return [] }
        return [ShepherdTool(
            name: "review_diff",
            description: "Ready a native diff review of the git diff in Shepherd's side pane (its Changes tab). Returns immediately; "
                + "the pane does not open by itself: Shepherd marks it, and the user opens it when they choose. "
                + "Their line comments and summary arrive later as a regular message when they submit. "
                + "Use cwd to review another repository or worktree without changing the agent's directory. "
                + "Reuses the agent's review and reloads it. "
                + "Changing cwd discards the previous review, unless it holds unsent comments: then the request is not shown. Use before finalizing substantial changes.",
            parameters: Schema.object([
                ("reference", Schema.string("Git commit, range, or branch to diff, such as 'master..HEAD' or a commit hash; "
                    + "omit for the working tree versus HEAD")),
                ("cwd", Schema.string("Repository or worktree directory to review, such as '~/src/project-worktree'; "
                    + "omit to use the agent's directory, including when a review is already open")),
            ])
        ) { arguments, host in
            let reply = try host.request(payload("requestReview", ["cwd": try optionalString(arguments, "cwd"), "reference": try optionalString(arguments, "reference")]),
                                         timeoutMessage: "Shepherd did not reply in time")
            guard let text = reply["text"] as? String else { throw ToolFailure("Shepherd review reply did not include text") }
            return text
        }]
    }
}
