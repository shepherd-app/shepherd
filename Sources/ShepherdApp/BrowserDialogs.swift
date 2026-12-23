import AppKit

/// What a page asks of whoever is using it. `from` is the asking frame's host ("" for none).
enum BrowserPageDialog: Equatable {
    case alert(String, from: String)
    case confirm(String, from: String)
    case prompt(String, text: String, from: String)
    case files(multiple: Bool, folders: Bool)
}

enum BrowserDialogAnswer: Equatable {
    case cancel, ok
    case text(String)
    case files([URL])
}

/// Puts `dialog` on `window` and reports the user's answer. Answers how to take it down again.
typealias BrowserDialogPresenter = @MainActor (BrowserPageDialog, NSWindow,
                                               @escaping @MainActor (BrowserDialogAnswer) -> Void) -> (@MainActor () -> Void)

/// A dialog the user is being asked. The page's scripts wait on its answer, which is given once.
@MainActor
final class BrowserOpenDialog {
    private var answer: (@MainActor (BrowserDialogAnswer?) -> Void)?
    var takeDown: (@MainActor () -> Void)?

    init(answer: @escaping @MainActor (BrowserDialogAnswer?) -> Void) { self.answer = answer }

    /// Nil: the user was not the one to answer.
    func finish(_ reply: BrowserDialogAnswer?) {
        let waiting = answer
        answer = nil
        waiting?(reply)
    }
}

/// The system's own sheets for a page's dialogs and file chooser.
@MainActor
enum BrowserDialogSheet {
    static func present(_ dialog: BrowserPageDialog, on window: NSWindow,
                        answer: @escaping @MainActor (BrowserDialogAnswer) -> Void) -> (@MainActor () -> Void) {
        let message: String, host: String
        var field: NSTextField?
        var cancels = true
        switch dialog {
        case .files(let multiple, let folders):
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = multiple
            panel.canChooseDirectories = folders
            panel.canChooseFiles = true
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { answer(response == .OK ? .files(panel.urls) : .cancel) }
            }
            return { window.endSheet(panel) }
        case .alert(let text, let from):
            (message, host, cancels) = (text, from, false)
        case .confirm(let text, let from):
            (message, host) = (text, from)
        case .prompt(let text, let initial, let from):
            (message, host) = (text, from)
            let input = NSTextField(string: initial)
            input.frame.size.width = 260
            field = input
        }
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? "This page says" : "\(host) says"
        alert.informativeText = String(message.prefix(2000))
        alert.addButton(withTitle: "OK")
        if cancels { alert.addButton(withTitle: "Cancel") }
        if let field {
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        let input = field
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn else { return answer(.cancel) }
                answer(input.map { BrowserDialogAnswer.text($0.stringValue) } ?? .ok)
            }
        }
        return { window.endSheet(alert.window) }
    }
}
