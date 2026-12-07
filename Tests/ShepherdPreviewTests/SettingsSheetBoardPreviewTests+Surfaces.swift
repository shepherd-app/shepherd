import Testing

/// Every SettingsSheetBoardPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SettingsSheetBoardPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case fleetAddMac
        case fleetAddMacOverSSH
        case fleetAddDevice
        case fleetDeviceAdded
        case fleetPage
        case fleetIgnored
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .fleetAddMac: try await fleetAddMac()
        case .fleetAddMacOverSSH: try await fleetAddMacOverSSH()
        case .fleetAddDevice: try await fleetAddDevice()
        case .fleetDeviceAdded: try await fleetDeviceAdded()
        case .fleetPage: try await fleetPage()
        case .fleetIgnored: try await fleetIgnored()
        }
    }
}
