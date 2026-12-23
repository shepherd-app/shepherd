import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What VoiceOver is told about a list whose highlight the arrow keys move while a field keeps the keyboard: the row ↵ runs, in
/// the words the row itself is labelled with. Said from the key handlers and after typing settles, never from the highlight
/// changing, which hover and a refreshed list do too.
public struct SHRowSpeech: Sendable {
    let isOn: @MainActor @Sendable () -> Bool
    let post: @MainActor @Sendable (String) -> Void

    public init(isOn: @escaping @MainActor @Sendable () -> Bool, post: @escaping @MainActor @Sendable (String) -> Void) {
        self.isOn = isOn
        self.post = post
    }

    public static let voiceOver = SHRowSpeech(isOn: {
        #if os(macOS)
        NSWorkspace.shared.isVoiceOverEnabled
        #else
        UIAccessibility.isVoiceOverRunning
        #endif
    }, post: { AccessibilityNotification.Announcement($0).post() })

    /// Says `words`, built only while VoiceOver is on; nil says nothing. A key that stayed on the row at the end of the list
    /// says it again, which is how the end is heard.
    @MainActor public func say(_ words: @MainActor () -> String?) {
        guard isOn(), let words = words() else { return }
        post(words)
    }
}

/// The rows' spoken labels, which the rows and `SHRowSpeech` share.
extension SHRowSpeech {
    public static func palette(title: String, context: String?) -> String {
        [title, context].compactMap(\.self).joined(separator: ", ")
    }

    public static func jump(title: String, meta: String, tag: String?) -> String {
        [title, meta, tag].compactMap(\.self).joined(separator: ", ")
    }
}

extension View {
    /// Once `typed` has rested, says the row ↵ would run, or the list's empty words; the next keystroke cancels it. Nil is a
    /// list closed or nothing typed.
    public func shSpeaksAfterTyping(_ typed: String?, speech: SHRowSpeech = .voiceOver,
                                    words: @escaping @MainActor () -> String?) -> some View {
        task(id: typed) {
            guard typed != nil else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            speech.say(words)
        }
    }
}
