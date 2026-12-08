import Foundation
import ShepherdProtocol

/// `/btw <question>`: a command of Shepherd's own in a local thread's slash menu that never reaches pi. Sending one starts a side
/// chat: a read-only fork of the thread's conversation as it is now, in the thread's side pane (`SidePaneTab.sideChat`), which
/// the question goes to. The thread itself is left alone: nothing is added to its conversation or its queue, and a turn it is
/// running goes on.
enum SlashBtw {
    /// Its tag in the menu reads "side chat".
    static let source = "shepherd.btw"
    static let tag = "side chat"

    static let command = NativeCommand(name: "btw", description: "Ask a side question in a read-only fork of this thread, beside it",
                                       source: source, arguments: "<question>")

    /// The question after `/btw` (any case, any whitespace after it, on any line), trimmed; "" for `/btw` alone; nil for any
    /// other draft ("/btwx", "btw …", "/review").
    static func parse(_ draft: String) -> String? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4, text.prefix(4).lowercased() == "/btw" else { return nil }
        let rest = text.dropFirst(4)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
