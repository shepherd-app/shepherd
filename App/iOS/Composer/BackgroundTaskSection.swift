import SwiftUI
import ShepherdRemote
import ShepherdUI
import ShepherdViews

/// The agent's background tasks above the composer, scrolling inside past the room the composer may take. It reads that room
/// itself, so a keyboard coming up redraws this and not the composer.
struct BackgroundTaskSection: View {
    let store: NativeThreadStore
    let size: SHSubagentTraySize
    let enabled: Bool
    @ScaledMetric(relativeTo: .body) private var rowsMaxHeight = MobileLayout.trayRowsMaxHeight
    @Environment(\.composerMaxHeight) private var composerMaxHeight

    var body: some View {
        BackgroundTaskTray(store: store, size: size, enabled: enabled,
                           rowsMaxHeight: min(rowsMaxHeight, composerMaxHeight * MobileLayout.trayShare))
    }
}
