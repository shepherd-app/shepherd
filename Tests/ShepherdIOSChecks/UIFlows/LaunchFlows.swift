import XCTest

/// Launches that land on the screen the last launch left (`FIXTURE_RESTORED`): the first frame after the launch screen is the final layout.
final class LaunchFlows: FlowCase {
    /// The app starts on the home screen (the sidebar beside the overview on regular width, the Home tab on a phone).
    func testLaunchHome() {
        launch("home", settle: 6, watching: [])
    }
}
