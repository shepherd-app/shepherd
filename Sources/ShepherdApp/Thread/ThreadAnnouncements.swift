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

extension View {
    /// A local thread's sends that failed, said where the person is on it. Its turns and questions
    /// are `ThreadBanners`'.
    func announcesUnsentMessages(of store: NativeThreadStore, watched: @escaping @MainActor () -> Bool) -> some View {
        modifier(ThreadAnnouncements(store: store) { ($0 == .notSent || $0 == .deliveryUnknown) && watched() })
    }
}
