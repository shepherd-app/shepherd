import SwiftUI
import ShepherdRemote

extension ThreadAnnouncement {
    @MainActor func post() {
        AccessibilityNotification.Announcement(text).post()
    }
}

/// Tells VoiceOver what a thread's store announces, where `speaks` says the person is on it.
struct ThreadAnnouncements: ViewModifier {
    let store: NativeThreadStore
    let speaks: @MainActor (ThreadAnnouncement) -> Bool

    func body(content: Content) -> some View {
        content.onChange(of: store.announcement) { _, event in
            guard let announcement = event?.announcement, speaks(announcement) else { return }
            announcement.post()
        }
    }
}
