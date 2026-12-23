#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Puts `text` on the clipboard, for a shared view's Copy.
@MainActor public func copyToClipboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}
