import Foundation
import ShepherdProtocol

extension ShepherdTools {
    /// What is handed to the model inline as an image; a larger PNG is left as its file.
    static let designImageBytesMax = 4_500_000
    static let designNoteLength = 500
    static let designAspects = ["summary", "image", "html", "element", "tokens", "changes"]
    private static let designRefsTimeout: TimeInterval = 60

    /// A thread with the Design tool can show a current board before it holds a reference.
    /// Reading and annotating sent copies remain gated by SHEPHERD_DESIGN_REFS.
    static func designReferences(_ context: Context) -> [ShepherdTool] {
        guard context.designID.isEmpty, context.designTools || !context.designRefs.isEmpty else { return [] }
        let targeted = context.designTools
        let target: [(String, String)] = targeted ? [
            ("designID", Schema.string("The design ID from design_list")),
            ("path", Schema.string("Board path from design_read, e.g. A.dc.html")),
        ] : []
        let tools = [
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
                description: "Show a pinned, explorable board card inline in this thread. "
                    + (targeted ? "Use designID and path for a current board when the user asks. board_render is private inspection. " : "")
                    + "Use ref alone for a copy sent to this thread. Include source to propose a change, or source and title for a new draft. "
                    + "Only the user adds or applies it from the card.",
                parameters: Schema.object(target + [
                    ("ref", Schema.string("The ref of a design-ref record in this thread")),
                    ("source", Schema.string("Whole .dc.html source with $preview set")),
                    ("title", Schema.string("A new board's title")),
                ], required: targeted ? [] : ["ref"])
            ) { arguments, host in
                let ref = try optionalString(arguments, "ref")
                let designID = try optionalString(arguments, "designID")
                let path = try optionalString(arguments, "path")
                let source = try optionalString(arguments, "source")
                let title = try optionalString(arguments, "title")
                let request: [String: Any]
                if let ref {
                    guard designID == nil, path == nil, source != nil || title == nil else {
                        throw ToolFailure("Use ref or designID and path. A title requires source.")
                    }
                    request = source.map { payload("designPropose", ["reference": ref, "source": $0, "title": title]) }
                        ?? payload("designGet", ["reference": ref, "what": "summary"])
                } else {
                    guard targeted, let designID, !designID.isEmpty else {
                        throw ToolFailure("Give a designID and board path or a sent ref.")
                    }
                    request = payload("designShow", ["designID": designID, "path": path, "source": source, "title": title])
                }
                let reply = try host.request(request, timeout: designRefsTimeout, timeoutMessage: "Shepherd did not reply in time", codedResultsFail: false)
                guard let answer = reply["answer"] as? [String: Any], let lookedAt = answer["lookedAt"] as? [String: Any],
                      let raw = lookedAt["payload"] as? String, let id = UUID(uuidString: raw) else {
                    throw ToolFailure("Shepherd's design_show reply had no copy to show")
                }
                let text = ref != nil && source == nil
                    ? "Showed \(scalarText(lookedAt["title"])) in the thread, as it was when sent."
                    : scalarText(answer["text"])
                return NativeThreadMessage.boardReceipt(id, text: text)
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
        return context.designRefs.isEmpty ? tools.filter { $0.name == "design_show" } : tools
    }
}
