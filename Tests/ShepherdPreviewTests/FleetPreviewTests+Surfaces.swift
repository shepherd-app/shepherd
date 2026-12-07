import Testing

/// Every FleetPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension FleetPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case settingsFleetWithMacs
        case settingsFleetAloneAndWithTheServiceOff
        case settingsFleetNotServing
        case addAMac
        case addAMacWithOneChosenAndTheCodeHalfEntered
        case addAMacWithNobodyFoundAndAWrongCode
        case addAMacByCodeThroughICloudWithNobodyFound
        case addAMacByCodeWithNoICloudAccount
        case joinAFleet
        case joinAFleetOpeningTheCode
        case joinedAndExpired
        case settingsFleetWithDevices
        case settingsFleetDevicesWithNone
        case settingsFleetWithMigratedMacRowsDevicesAndTheListener
        case settingsFleetOnAFreshMac
        case addAMigratedMacToTheFleet
        case addADeviceShowsTheCodeAndItsQR
        case addADeviceAddedAndExpired
    }

    @Test(arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .settingsFleetWithMacs: try await settingsFleetWithMacs()
        case .settingsFleetAloneAndWithTheServiceOff: try await settingsFleetAloneAndWithTheServiceOff()
        case .settingsFleetNotServing: try await settingsFleetNotServing()
        case .addAMac: try await addAMac()
        case .addAMacWithOneChosenAndTheCodeHalfEntered: try await addAMacWithOneChosenAndTheCodeHalfEntered()
        case .addAMacWithNobodyFoundAndAWrongCode: try await addAMacWithNobodyFoundAndAWrongCode()
        case .addAMacByCodeThroughICloudWithNobodyFound: try await addAMacByCodeThroughICloudWithNobodyFound()
        case .addAMacByCodeWithNoICloudAccount: try await addAMacByCodeWithNoICloudAccount()
        case .joinAFleet: try await joinAFleet()
        case .joinAFleetOpeningTheCode: try await joinAFleetOpeningTheCode()
        case .joinedAndExpired: try await joinedAndExpired()
        case .settingsFleetWithDevices: try await settingsFleetWithDevices()
        case .settingsFleetDevicesWithNone: try await settingsFleetDevicesWithNone()
        case .settingsFleetWithMigratedMacRowsDevicesAndTheListener: try await settingsFleetWithMigratedMacRowsDevicesAndTheListener()
        case .settingsFleetOnAFreshMac: try await settingsFleetOnAFreshMac()
        case .addAMigratedMacToTheFleet: try await addAMigratedMacToTheFleet()
        case .addADeviceShowsTheCodeAndItsQR: try await addADeviceShowsTheCodeAndItsQR()
        case .addADeviceAddedAndExpired: try await addADeviceAddedAndExpired()
        }
    }
}
