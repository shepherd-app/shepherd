import AppKit
@testable import ShepherdApp

/// The composer's key monitor under `view` that listens for `action`'s chord.
@MainActor
func composerKeyMonitor(in view: NSView, action: ShortcutAction = .alternateSend) -> ComposerKeyMonitor? {
    if let reader = view as? ComposerWindowReader.Reader,
       reader.monitor?.chord() == KeybindingsStore.shared.chord(for: action) { return reader.monitor }
    return view.subviews.lazy.compactMap { composerKeyMonitor(in: $0, action: action) }.first
}
