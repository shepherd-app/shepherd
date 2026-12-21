import Foundation

extension ShepherdTools {
    // The copies of design pieces the user sent this thread: design_get reads one, design_show draws one (or a board the
    // agent drew) in the thread as a card, design_note leaves a note on one's canvas. Shepherd keeps the copies and answers
    // only from them, never from the design as it is now. (`shepherd-design-refs.ts`.) Inert in a design's own agent.

    /// What is handed to the model inline as an image; a larger PNG is left as its file.
    static let designImageBytesMax = 4_500_000
    static let designNoteLength = 500
    static let designAspects = ["summary", "image", "html", "element", "tokens", "changes"]
    private static let designRefsTimeout: TimeInterval = 60

    /// pi registers the three once the thread holds a reference: at load when `SHEPHERD_DESIGN_REFS` is `granted`, otherwise at
    /// the first message that carries a design-ref fence, which a tool server cannot see. Both values offer the tools here.
    static func designReferences(_ context: Context) -> [ShepherdTool] {
        guard !context.designRefs.isEmpty, context.designID.isEmpty else { return [] }
        return [
            ShepherdTool.blocks(
                name: "design_get",
                description: "Read the copy of a design piece the user sent you in this thread (a design-ref record's ref): what it was when sent, "
                    + "never the design as it is now. what: summary (label, size, the revision it was sent at, other versions sent here), "
                    + "image (a PNG at twice its size; a whole design's: each board's), html (the board as a standalone page), "
                    + "element (the element's markup as drawn and its computed styles), "
                    + "tokens (the design system tokens it uses, with the source file and line of each in the project), "
                    + "changes (what changed from the previous version of the piece sent to this thread). "
                    + "Read only; a newer version reaches you only when the user sends it.",
                parameters: Schema.object([
                    ("ref", Schema.string("The ref of a design-ref record in this thread, e.g. shepherd-design-ref://local/…")),
                    ("what", Schema.words(designAspects, "What to read")),
                ], required: ["ref", "what"])
            ) { arguments, host in
                let reply = try host.request(payload("designGet", ["reference": scalarText(arguments["ref"]), "what": scalarText(arguments["what"])]),
                                             timeout: designRefsTimeout, timeoutMessage: "Shepherd did not reply in time", codedResultsFail: false)
                guard let answer = reply["answer"] as? [String: Any], let text = answer["text"] as? String else {
                    throw ToolFailure("Shepherd's design_get reply had no answer")
                }
                var content: [ToolContent] = [.text(text)]
                // The path in the text still says where the picture is when it cannot be read here.
                if let path = answer["image"] as? String, let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int,
                   size <= designImageBytesMax, let data = FileManager.default.contents(atPath: path) {
                    content.append(.image(data: data.base64EncodedString(), mimeType: "image/png"))
                }
                return content
            },
            ShepherdTool(
                name: "design_show",
                description: "Show the user a board or element you were sent (a design-ref record's ref) as a picture in this thread, "
                    + "as it was when sent. Use it when the user asks what a design looks like instead of describing it. "
                    + "With source (a whole .dc.html board, as a design's boards are written), show a board you drew instead: "
                    + "with title, a new board for ref's design; without, a change to ref's board. Neither reaches the design "
                    + "until the user adds or applies it from the thread.",
                parameters: Schema.object([
                    ("ref", Schema.string("The ref of a design-ref record in this thread")),
                    ("source", Schema.string("A board you drew: its whole .dc.html source, with $preview set")),
                    ("title", Schema.string("A new board's title, e.g. \"B · Pay on phone\"")),
                ], required: ["ref"])
            ) { arguments, host in
                let ref = scalarText(arguments["ref"])
                let source = arguments["source"] as? String
                let reply = try host.request(
                    source != nil
                        ? payload("designPropose", ["reference": ref, "source": source, "title": arguments["title"] as? String])
                        : payload("designGet", ["reference": ref, "what": "summary"]),
                    timeout: designRefsTimeout, timeoutMessage: "Shepherd did not reply in time", codedResultsFail: false)
                let answer = reply["answer"] as? [String: Any]
                guard let lookedAt = answer?["lookedAt"] as? [String: Any], lookedAt["payload"] is String else {
                    throw ToolFailure("Shepherd's design_show reply had no copy to show")
                }
                return source != nil ? scalarText(answer?["text"]) : "Showed \(lookedAt["title"].map { scalarText($0) } ?? ref) in the thread, as it was when sent."
            },
            ShepherdTool(
                name: "design_note",
                description: "Leave a short note on a board or element of a design the user sent you in this thread (a design-ref record's ref), "
                    + "shown to the user on the design's canvas as this thread's pin: say what you did with it, e.g. "
                    + "\"Implemented in #142 on agent/checkout-funnel.\" Plain text, one short paragraph (at most 500 characters). "
                    + "A new note on the same piece replaces your last. Leave one when the work is done, not as you go.",
                parameters: Schema.object([
                    ("ref", Schema.string("The ref of a board or element design-ref record in this thread")),
                    ("text", Schema.string("The note: plain text, at most 500 characters", maxLength: designNoteLength)),
                ], required: ["ref", "text"])
            ) { arguments, host in
                let ref = scalarText(arguments["ref"])
                let reply = try host.request(payload("designNote", ["reference": ref, "text": scalarText(arguments["text"])]),
                                             timeout: designRefsTimeout, timeoutMessage: "Shepherd did not reply in time", codedResultsFail: false)
                guard let note = reply["note"] as? [String: Any], let text = note["text"] as? String else { throw ToolFailure("Shepherd's design_note reply had no note") }
                return "Left a note on \(ref): \(text)"
            },
        ]
    }
}
