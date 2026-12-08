import Foundation
import ShepherdProtocol

/// `/btw <question>`: a command of Shepherd's own in an ordinary thread's slash menu, on the Mac, iPhone and iPad, that never
/// reaches pi. Sending one asks the thread's host for a side chat (`RemoteAgentAction.startSideChat`): a read-only fork of the
/// thread's conversation as it is now, beside the thread, which the question goes to. The thread itself is left alone: nothing is
/// added to its conversation or its queue, and a turn it is running goes on.
public enum SlashBtw {
    /// Its tag in the menu reads "side chat".
    public static let source = "shepherd.btw"
    public static let tag = "side chat"

    public static let command = NativeCommand(name: "btw", description: "Ask a side question in a read-only fork of this thread, beside it",
                                              source: source, arguments: "<question>")

    /// The question after `/btw` (any case, any whitespace after it, on any line), trimmed; "" for `/btw` alone; nil for any
    /// other draft ("/btwx", "btw …", "/review").
    public static func parse(_ draft: String) -> String? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4, text.prefix(4).lowercased() == "/btw" else { return nil }
        let rest = text.dropFirst(4)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
