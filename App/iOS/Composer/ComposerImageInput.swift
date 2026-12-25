import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ShepherdRemote
import ShepherdUI

/// Prepares one image at a time, so a drop of large photos never holds more than one decoded original.
private let preparing = NSLock()

/// Images reach the composer from Photos, the Files picker, a paste and a drop. Each source hands its
/// items to `ComposerImageInput` (which takes the images and names why it refused the rest), and the
/// ones it took are resized for the send the way the Mac's drop does, one at a time, so no original
/// stays in memory once its resized copy is made.
extension ComposerState {
    private struct Outcome: Sendable {
        var item: ComposerImageInput.Item
        /// Nil when the item was never loaded (not an image, or past the room) or could not be read.
        var prepared: Prepared?
        /// An image the message had no room for, so it was left unread: not a failure.
        var full = false
    }

    /// Dropped or pasted items. Every load starts here, before this returns: a drop's providers can
    /// stop being readable once the drop handler has returned. Each provider's file is resized inside
    /// its own callback, the only time its (security scoped) file is reachable.
    func attach(providers: [NSItemProvider]) {
        pendingImports += 1
        let pixels = MobileLayout.attachmentThumbnailPixels
        let slots = ComposerImageInput.Slots(room: room)
        var outcomes: [AsyncStream<Outcome>] = []
        for (index, provider) in providers.enumerated() {
            let types = provider.registeredTypeIdentifiers
            let item = ComposerImageInput.Item(typeIdentifiers: types, name: provider.suggestedName)
            let (stream, out) = AsyncStream.makeStream(of: Outcome.self)
            outcomes.append(stream)
            let imageType = ComposerImageInput.imageType(of: item)
            let byURL = imageType == nil && types.contains(UTType.fileURL.identifier)
            guard imageType != nil || byURL else {
                // Not an image: planned (and refused) without a load.
                out.yield(Outcome(item: item))
                out.finish()
                continue
            }
            if let imageType {
                guard slots.claim(item) else {
                    // An image the message has no room for: refused without a load.
                    out.yield(Outcome(item: item, full: true))
                    out.finish()
                    continue
                }
                let name = ComposerImageInput.name(item.name, type: imageType, number: index + 1, of: providers.count)
                provider.loadFileRepresentation(forTypeIdentifier: imageType) { url, _ in
                    out.yield(Outcome(item: item, prepared: url.flatMap { Self.prepare(file: $0, name: name, pixels: pixels) }))
                    out.finish()
                }
            } else {
                // Offered only as a file's URL: the file says what it is.
                provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else {
                        out.yield(Outcome(item: item))
                        out.finish()
                        return
                    }
                    let resolved = ComposerImageInput.Item(fileURL: url)
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    // Only a file that is an image takes a slot, so a PDF before it leaves the slot for the next.
                    let isImage = ComposerImageInput.imageType(of: resolved) != nil
                    guard !isImage || slots.claim(resolved) else {
                        out.yield(Outcome(item: resolved, full: true))
                        out.finish()
                        return
                    }
                    let prepared = isImage ? Self.prepare(file: url, name: resolved.name ?? url.lastPathComponent, pixels: pixels) : nil
                    out.yield(Outcome(item: resolved, prepared: prepared))
                    out.finish()
                }
            }
        }
        Task {
            var items: [ComposerImageInput.Item] = []
            var results: [Outcome] = []
            for stream in outcomes {
                let outcome = await stream.first { _ in true }
                results.append(outcome ?? Outcome(item: .init(typeIdentifiers: [])))
                items.append(results[results.count - 1].item)
            }
            let plan = ComposerImageInput.plan(items, room: room)
            var errors: [String] = []
            var failures = 0
            // The slots were taken as the images were found, so what was prepared is what fits.
            for outcome in results where ComposerImageInput.imageType(of: outcome.item) != nil && !outcome.full {
                if let image = outcome.prepared {
                    if let error = append(image) { errors.append(error) }
                } else {
                    failures += 1
                }
            }
            pendingImports -= 1
            report(plan, errors: errors, failures: failures, failure: "couldn't be loaded")
        }
    }

    /// A drop on the composer: images attach, plain text joins the draft, anything else is refused by name. With images
    /// off, text still joins and the rest is refused. Loads start before this returns, as `attach(providers:)`'s do.
    func drop(_ providers: [NSItemProvider], into store: NativeThreadStore, takesImages: Bool) {
        var others: [NSItemProvider] = []
        var texts: [AsyncStream<String>] = []
        for provider in providers {
            guard ComposerImageInput.isText(.init(typeIdentifiers: provider.registeredTypeIdentifiers, name: provider.suggestedName)) else {
                others.append(provider)
                continue
            }
            let (stream, out) = AsyncStream.makeStream(of: String.self)
            texts.append(stream)
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                if let text { out.yield(text) }
                out.finish()
            }
        }
        if !others.isEmpty {
            if takesImages {
                attach(providers: others)
            } else {
                attachmentError = "This agent does not support image attachments."
            }
        }
        guard !texts.isEmpty else { return }
        Task {
            for stream in texts {
                guard let text = await stream.first(where: { _ in true }) else { continue }
                let draft = ComposerInsertion.inserting(text, into: store.draft)
                if draft != store.draft { store.draft = draft }
            }
        }
    }

    /// Files the Files picker returned (security scoped).
    func attach(files: [URL]) async {
        let plan = ComposerImageInput.plan(files.map { .init(fileName: $0.lastPathComponent) }, room: room)
        pendingImports += 1
        let pixels = MobileLayout.attachmentThumbnailPixels
        var errors: [String] = []
        var failures = 0
        for accepted in plan.accepted {
            let url = files[accepted.index]
            let scoped = url.startAccessingSecurityScopedResource()
            let prepared = await Task.detached(priority: .userInitiated) { Self.prepare(file: url, name: accepted.name, pixels: pixels) }.value
            if scoped { url.stopAccessingSecurityScopedResource() }
            if let prepared {
                if let error = append(prepared) { errors.append(error) }
            } else {
                failures += 1
            }
        }
        pendingImports -= 1
        report(plan, errors: errors, failures: failures, failure: "couldn't be read")
    }

    /// The file's image resized for the send, one at a time; nil when it can't be read. The file is mapped, not read
    /// whole, and its decoded original is gone before this returns.
    private nonisolated static func prepare(file url: URL, name: String, pixels: CGSize) -> Prepared? {
        preparing.lock()
        defer { preparing.unlock() }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return prepare(data, name: name, thumbnailPixels: pixels)
    }

    private func report(_ plan: ComposerImageInput.Plan, errors: [String], failures: Int, failure: String) {
        var said = errors
        if let message = plan.message { said.append(message) }
        if failures > 0 { said.append("\(failures) image(s) \(failure). Try again.") }
        attachmentError = said.isEmpty ? nil : said.joined(separator: " ")
    }
}

/// The composer's one drop target (`ComposerState.drop`). Text dropped on the field itself lands where it falls.
struct ComposerDropTarget: ViewModifier {
    let state: ComposerState
    let store: NativeThreadStore
    let takesImages: Bool
    @Binding var targeted: Bool

    func body(content: Content) -> some View {
        content.onDrop(of: [.item], isTargeted: $targeted) { providers in
            state.drop(providers, into: store, takesImages: takesImages)
            return true
        }
    }
}

/// The text view the composer's field is made of, taking a pasted image where it would otherwise
/// offer no Paste: an image alone on the pasteboard is attached; anything with words in it pastes as text.
/// A cut or copied skill chip reads as its token elsewhere and pastes back here as a chip, as on the Mac.
final class ComposerPasteTextView: UITextView {
    var pasteboard = UIPasteboard.general
    /// Whether pasted chips are drawn for dark.
    var dark = false
    /// Set while the thread can take images.
    var pasteImages: (([NSItemProvider]) -> Void)?
    /// A hardware keyboard's keys, for dictation's hold-to-talk key (iPad): true when a press was taken.
    var presses: ((UIKeyboardHIDUsage, Bool) -> Bool)?
    /// A hardware keyboard's key the composer may take, after dictation; the on-screen keyboard's Return never comes here.
    var composerKey: ((SHComposerKey.Key, EventModifiers, Bool) -> Bool)?

    /// Tab with no modifier, on a hardware keyboard: true when it was taken.
    var tab: (() -> Bool)?

    /// Replaces `range` with `words` as an edit undo takes back.
    func put(_ words: String, at range: NSRange) {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length), let target = textRange(from: start, to: end) else { return }
        replace(target, withText: words)
    }

    /// An input method is setting its marked text.
    private(set) var composing = false

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        compose { super.setMarkedText(markedText, selectedRange: selectedRange) }
    }

    override func setAttributedMarkedText(_ markedText: NSAttributedString?, selectedRange: NSRange) {
        compose { super.setAttributedMarkedText(markedText, selectedRange: selectedRange) }
    }

    /// An input method composes in the field's words, which can't change under it: the space beside a skill chip goes
    /// in before it starts.
    private func compose(_ set: () -> Void) {
        let nested = composing
        composing = true
        defer { composing = nested }
        if !nested, markedTextRange == nil {
            var selection = selectedRange
            let spaces = SHSkillChips.spaces(for: "x", replacing: selection, in: textStorage)
            if !spaces.lead.isEmpty || !spaces.trail.isEmpty {
                // Plain words, never the chip's attributes.
                typingAttributes[.attachment] = nil
                if !spaces.trail.isEmpty { put(spaces.trail, at: NSRange(location: NSMaxRange(selection), length: 0)) }
                if !spaces.lead.isEmpty {
                    put(spaces.lead, at: NSRange(location: selection.location, length: 0))
                    selection.location += 1
                }
                selectedRange = selection
            }
        }
        set()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let taken = presses.filter { press in
            guard let key = press.key else { return false }
            if key.keyCode == .keyboardTab, key.modifierFlags.isDisjoint(with: [.shift, .control, .alternate, .command]), tab?() == true { return true }
            return self.presses?(key.keyCode, true) ?? false
        }
        let rest = presses.subtracting(taken)
        let left = rest.filter { !takesComposerKey($0) }
        if !left.isEmpty { super.pressesBegan(left, with: event) }
    }

    private func takesComposerKey(_ press: UIPress) -> Bool {
        guard let composerKey, let key = press.key else { return false }
        let pressed: SHComposerKey.Key
        switch key.keyCode {
        case .keyboardReturnOrEnter, .keypadEnter: pressed = .enter
        case .keyboardTab: pressed = .tab
        case .keyboardEscape: pressed = .escape
        default: return false
        }
        var modifiers: EventModifiers = []
        if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
        if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if key.modifierFlags.contains(.command) { modifiers.insert(.command) }
        return composerKey(pressed, modifiers, markedTextRange != nil)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { _ = self.presses?(key.keyCode, false) } }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { _ = self.presses?(key.keyCode, false) } }
        super.pressesCancelled(presses, with: event)
    }

    private var pastesImages: Bool {
        pasteImages != nil && pasteboard.hasImages && !pasteboard.hasStrings
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pastesImages { return true }
        // The composer is always in a thread, whose find bar answers ⌘F (`PadThreadFindBar`). The field's Find (the system's Edit ▸
        // Find, ⌘F) would take the key first and, with no find interaction, do nothing.
        if action == #selector(find(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if pastesImages, let pasteImages {
            pasteImages(pasteboard.itemProviders)
        } else if !pasteChips() {
            super.paste(sender)
        }
    }

    override func copy(_ sender: Any?) {
        if !copyChips() { super.copy(sender) }
    }

    override func cut(_ sender: Any?) {
        let range = selectedRange
        guard copyChips() else { return super.cut(sender) }
        // Asked as a key would be, so the space a neighboring chip needs stays, in the one edit undo takes back.
        guard delegate?.textView?(self, shouldChangeTextIn: range, replacementText: "") ?? true else { return }
        put("", at: range)
        delegate?.textViewDidChange?(self)
    }

    /// Puts a selection that holds a chip on the pasteboard, each chip as its token; false when it holds none, which
    /// UIKit copies as it does.
    private func copyChips() -> Bool {
        let selected = textStorage.attributedSubstring(from: selectedRange)
        let words = SHSkillChips.text(of: selected)
        guard words != selected.string else { return false }
        pasteboard.items = [[UTType.utf8PlainText.identifier: words, SHSkillChips.pasteboardType: Data()]]
        return true
    }

    /// Words copied with a chip in them, their chips made again; false for any other pasteboard.
    private func pasteChips() -> Bool {
        guard isEditable, markedTextRange == nil, pasteboard.contains(pasteboardTypes: [SHSkillChips.pasteboardType]),
              let words = pasteboard.string, let target = selectedTextRange else { return false }
        var attributes = typingAttributes
        attributes[.attachment] = nil
        guard let chips = SHSkillChips.attributed(words, tokens: ComposerSkillToken.ranges(in: words), name: ComposerSkillToken.name,
                                                  attributes: attributes, dark: dark) else { return false }
        let placed = SHSkillChips.placing(chips, replacing: selectedRange, in: textStorage, attributes: attributes)
        replace(target, withAttributedText: placed.words)
        selectedRange = NSRange(location: placed.caret, length: 0)
        delegate?.textViewDidChange?(self)
        delegate?.textViewDidChangeSelection?(self)
        return true
    }
}
