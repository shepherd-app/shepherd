#if os(iOS)
import SwiftUI
import UIKit

/// The find bar's field on iPhone and iPad. A UITextField rather than a TextField, which takes ⇧↩ as a plain Return before any key
/// command sees it, and on an iPhone Duo gives up the keyboard at each Return.
struct SHFindField: View {
    @Binding var text: String
    @Binding var focused: Bool
    let prompt: String
    let next: () -> Void
    let previous: () -> Void
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Field(text: $text, focused: $focused, prompt: prompt, font: .sh(.body, category: UIContentSizeCategory(dynamicTypeSize)),
              next: next, previous: previous, close: close)
    }

    private struct Field: UIViewRepresentable {
        @Binding var text: String
        @Binding var focused: Bool
        let prompt: String
        let font: UIFont
        let next: () -> Void
        let previous: () -> Void
        let close: () -> Void

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeUIView(context: Context) -> KeyField {
            let view = KeyField()
            view.delegate = context.coordinator
            view.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
            // The bar has one width: the field takes what its buttons leave, however long the words.
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return view
        }

        func updateUIView(_ view: KeyField, context: Context) {
            context.coordinator.parent = self
            view.previous = previous
            view.close = close
            view.font = font
            view.textColor = UIColor(Color.sh.textPrimary)
            view.tintColor = UIColor(Color.sh.lantern)
            view.attributedPlaceholder = NSAttributedString(string: prompt, attributes: [.foregroundColor: UIColor(Color.sh.textTertiary), .font: font])
            view.accessibilityLabel = prompt
            if view.text != text { view.text = text }
            // First responder follows `focused` after this update, never during it.
            if focused != view.isFirstResponder {
                DispatchQueue.main.async { [weak view] in
                    guard let view, focused != view.isFirstResponder else { return }
                    if focused { view.becomeFirstResponder() } else { view.resignFirstResponder() }
                }
            }
        }

        final class Coordinator: NSObject, UITextFieldDelegate {
            var parent: Field
            init(_ parent: Field) { self.parent = parent }

            @objc func edited(_ field: UITextField) { parent.text = field.text ?? "" }

            /// ↩ goes to the next match and leaves the keyboard here for the one after.
            func textFieldShouldReturn(_ field: UITextField) -> Bool {
                parent.next()
                return false
            }

            func textFieldDidBeginEditing(_ field: UITextField) { if !parent.focused { parent.focused = true } }
            func textFieldDidEndEditing(_ field: UITextField) { if parent.focused { parent.focused = false } }
        }
    }

    final class KeyField: UITextField {
        var previous: () -> Void = {}
        var close: () -> Void = {}

        override var keyCommands: [UIKeyCommand]? {
            let commands = [
                UIKeyCommand(title: "Previous Match", action: #selector(goPrevious), input: "\r", modifierFlags: .shift),
                UIKeyCommand(title: "Close Find", action: #selector(goClose), input: UIKeyCommand.inputEscape),
            ]
            for command in commands { command.wantsPriorityOverSystemBehavior = true }
            return commands + (super.keyCommands ?? [])
        }

        @objc private func goPrevious() { previous() }
        @objc private func goClose() { close() }
    }
}
#endif
