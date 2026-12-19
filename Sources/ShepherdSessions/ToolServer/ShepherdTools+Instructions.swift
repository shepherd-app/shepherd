import Foundation

extension ShepherdTools {
    // While Settings ▸ Experiments ▸ Suggested instructions is on for a thread, `SHEPHERD_SUGGEST_FILES` names the root files
    // it may suggest a line for, and suggest_instruction drafts one line for one of them. The line waits for the user: nothing
    // is written until they add it. (`shepherd-instructions.ts`; the rest of that extension hands pi the root instructions, which
    // is no tool.)
    static func suggestions(_ context: Context) -> [ShepherdTool] {
        let files = context.suggestFiles
        guard let first = files.first else { return [] }
        let outcomes: [String: @Sendable (String) -> String] = [
            "waiting": { "Suggested for \($0). The user decides whether to add it; nothing is written until they do." },
            "alreadyWaiting": { _ in "That line is already waiting for the user." },
            "dismissed": { _ in "The user dismissed that line before, so it is not suggested again." },
            "inFile": { "\($0) already has that line." },
        ]
        var properties = [
            ("line", Schema.string("The one line to add, a short imperative Markdown list item, such as '- Ask for join keys before adding an event.'")),
            ("reason", Schema.string("What happened that taught it, in one sentence the user reads before deciding")),
        ]
        if files.count > 1 {
            properties.append(("file", Schema.words(files, "AGENTS.md for how to work (the default); APPEND_SYSTEM.md only for a rule that must override everything else")))
        }
        return [ShepherdTool(
            name: "suggest_instruction",
            description: "Suggest one line for the user's root instructions (\(files.joined(separator: " or "))) after learning something the hard way: "
                + "a re-run, a failed check, or the user correcting you. The line must hold in every repository, not only this one "
                + "(a repository's own lessons belong in its AGENTS.md). Nothing is written: the user reads the line and your reason, "
                + "then adds it, edits it first, or dismisses it. Suggest rarely, one line at a time.",
            parameters: Schema.object(properties, required: ["line", "reason"])
        ) { arguments, host in
            // A file that is not one of the thread's falls back to the first, as the extension does.
            let file = (arguments["file"] as? String).flatMap { files.contains($0) ? $0 : nil } ?? first
            let reply = try host.request(payload("suggestInstruction", ["line": scalarText(arguments["line"]), "reason": scalarText(arguments["reason"]), "file": file]),
                                         timeout: 10, timeoutMessage: "Shepherd did not reply in time", codedResultsFail: false)
            guard reply["type"] as? String == "suggestion", let text = outcomes[scalarText(reply["outcome"])]?(file) else {
                let code = (reply["code"] as? String).map { " (\($0))" } ?? ""
                throw ToolFailure((reply["message"] as? String ?? "Shepherd did not take the suggestion") + code)
            }
            return text
        }]
    }
}
