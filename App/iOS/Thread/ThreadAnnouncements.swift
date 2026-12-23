import SwiftUI
import ShepherdProtocol
import ShepherdRemote

/// Tells VoiceOver that the thread on screen asked a question or ended its turn. A finished turn
/// follows the phone's Finished work notification switch, which is on by default.
struct ThreadAnnouncements: ViewModifier {
    let store: NativeThreadStore
    let watched: Bool
    @Environment(PushManager.self) private var push: PushManager?

    func body(content: Content) -> some View {
        content.onChange(of: store.announcement) { _, event in
            guard watched, let announcement = event?.announcement,
                  announcement != .turnFinished || push?.preferences.allows(.finished) != false else { return }
            AccessibilityNotification.Announcement(announcement.text).post()
        }
    }
}
