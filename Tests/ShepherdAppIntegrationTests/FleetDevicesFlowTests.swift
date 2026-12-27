import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Settings ▸ Fleet's Devices as the host's client: Add a device shows a code, a phone pairs with it, the
/// list shows it and Revoke ends it; the shared token's retirement says what holds it back; and this
/// Mac's own app is given a token for its direct connections. Scratch hosts as `FleetSettingsFlowTests`.
@Suite("Settings ▸ Fleet devices", .mainActorExclusive)
@MainActor
struct FleetDevicesFlowTests {
    typealias FleetApp = FleetSettingsFlowTests.FleetApp

    static func pair(_ device: FleetDeviceIntroduction, with app: FleetApp, code: String) async throws -> FleetDevicesResult {
        try await RemoteHostClient.fleetPairDevice(host: "127.0.0.1", port: try #require(app.port), code: code, device: device).result
    }

    static func introduction(_ name: String = "iPhone", kind: FleetDeviceKind = .iphone) -> (FleetDeviceIntroduction, token: String) {
        let token = FleetProtocol.makeToken()
        return (FleetDeviceIntroduction(deviceID: UUID(), name: name, kind: kind, tokenHash: FleetProtocol.hash(token)), token)
    }

    @Test func addADeviceShowsACodeAPhonePairsWithItAndRevokeEndsIt() async throws {
        let app = try await FleetApp("MacBook Pro", serving: true)
        defer { app.stop() }
        await app.model.refresh()
        #expect(app.model.deviceRows.isEmpty && app.model.deviceCode == nil)

        await app.model.startDeviceCode()
        let shown = try #require(app.model.deviceCode)
        #expect(shown.code.count == FleetProtocol.codeLength)
        #expect(app.model.snapshot.devices?.code?.attemptsLeft == FleetProtocol.maxCodeAttempts)
        // The QR names this Mac and the same code.
        let link = FleetProtocol.pairLink(code: shown.code, advertisedID: FleetProtocol.advertisedIDHash(try #require(app.model.snapshot.hostID)))
        #expect(FleetProtocol.parsePairLink(link)?.code == shown.code)
        #expect(FleetQRCode.image(of: link) != nil)

        let (phone, token) = Self.introduction()
        _ = try await Self.pair(phone, with: app, code: shown.code)
        try await eventuallyAsync("the device to be listed and the sheet to say so") {
            await app.model.refresh()
            return app.model.deviceCodeEnd == .added("iPhone") && app.model.deviceRows.map(\.title) == ["iPhone"]
        }
        let row = try #require(app.model.deviceRows.first)
        #expect(row.detail.hasPrefix("iPhone · paired ") && !row.connected)
        #expect(app.model.deviceCode == nil)

        let client = RemoteHostClient()
        defer { client.disconnect() }
        let dropped = Locked(false)
        client.onDisconnected = { _ in dropped.withValue { $0 = true } }
        _ = try await client.connect(host: "127.0.0.1", port: try #require(app.port), token: token, clientName: "iPhone")
        try await eventuallyAsync("the device to show connected") {
            await app.model.refresh()
            return app.model.deviceRows.first?.detail.hasSuffix("connected here") == true
        }

        await app.model.revokeDevice(row.id)
        #expect(app.model.deviceRows.isEmpty)
        try await eventuallyAsync("the device's connection to end") { dropped.current }
    }

    @Test func closingAddADeviceClosesItsCodeAndAnExpiredOneSaysSo() async throws {
        let app = try await FleetApp("MacBook Pro", serving: true)
        defer { app.stop() }
        await app.model.startDeviceCode()
        let code = try #require(app.model.deviceCode).code
        await app.model.stopDeviceCode()
        #expect(app.model.deviceCode == nil && app.model.deviceCodeEnd == .closed)

        let (phone, _) = Self.introduction()
        do { _ = try await Self.pair(phone, with: app, code: code); Issue.record("a closed code paired a device") }
        catch RemoteHostClientError.rejected(let refused, _) { #expect(refused == FleetProtocol.Code.notJoining) }
        #expect(app.model.deviceRows.isEmpty)
    }

    /// A phone that forgot the Mac, or was reinstalled, keeps its identity: pairing it again is reported as an add, not a dead code.
    @Test func pairingADeviceTheMacAlreadyHoldsSaysItWasAdded() async throws {
        let app = try await FleetApp("MacBook Pro", serving: true)
        defer { app.stop() }
        let (phone, _) = Self.introduction()
        for _ in 0..<2 {
            await app.model.startDeviceCode()
            _ = try await Self.pair(phone, with: app, code: try #require(app.model.deviceCode).code)
            try await eventuallyAsync("the sheet to say the phone was added") {
                await app.model.refresh()
                return app.model.deviceCodeEnd == .added("iPhone")
            }
            #expect(app.model.deviceRows.map(\.title) == ["iPhone"])
        }
    }

    /// The app's connection to a Mac of the fleet that doesn't hold a token of the app's own (one an earlier version made with the old
    /// shared token, which the Mac no longer takes) moves to a token the app's host made, which every Mac of the fleet takes; the id and
    /// the binding stay.
    @Test func aConnectionWithoutATokenOfTheAppsOwnMovesToOneTheAppsHostMade() async throws {
        let a = try await FleetApp("MacBook Pro"), b = try await FleetApp("Mac mini")
        defer { a.stop(); b.stop() }
        await b.model.startJoin()
        #expect(await a.model.pair(with: b.found, code: try #require(b.model.join?.code)))
        let defaults = ScratchDefaults()
        let store = RemoteHostStore(defaults: defaults, connects: false)
        store.addHost(name: "mini", host: "127.0.0.1", port: try #require(b.port), token: "an-old-shared-token", fleetManaged: true)
        let config = try #require(store.allConnections.first?.config)
        #expect(!config.ownToken)

        await a.model.refresh()
        await FleetConnections(hosts: store, fleet: a.model).sync(a.model.snapshot)
        let reloaded = try #require(RemoteHostStore(defaults: defaults, connects: false).allConnections.first?.config)
        #expect(reloaded.ownToken && reloaded.token != "an-old-shared-token" && reloaded.bindingID == config.bindingID && reloaded.id == config.id)
        #expect(store.allConnections.count == 1, "the Mac it already held is not added twice")
        let probe = RemoteHostClient()
        defer { probe.disconnect() }
        _ = try await probe.connect(host: "127.0.0.1", port: try #require(b.port), token: reloaded.token, clientName: "MacBook Pro", capabilities: [], fetchesState: false)
    }

    /// A phone pairs with a Mac by its Add a device code with no other Mac paired: code, list, revoke.
    @Test func aPhonePairsWithAMacThatHasNoOtherMac() async throws {
        let a = try await FleetApp("MacBook Pro")
        defer { a.stop() }
        await a.model.refresh()
        #expect(a.model.devicesReady && a.model.snapshot.enabled && a.model.rows.map(\.title) == ["This Mac"] && a.port == nil)
        #expect(a.model.offersDeviceCode, "a Mac with nothing paired, listening on nothing, offers Add a device")

        await a.model.startDeviceCode()
        #expect(a.port != nil, "the code is shown once the listener it is entered against is open")
        let (phone, phoneToken) = Self.introduction()
        _ = try await Self.pair(phone, with: a, code: try #require(a.model.deviceCode).code)
        try await eventuallyAsync("the phone to be listed") {
            await a.model.refresh()
            return a.model.deviceRows.map(\.title) == ["iPhone"] && a.model.deviceCodeEnd == .added("iPhone")
        }
        let onA = RemoteHostClient()
        defer { onA.disconnect() }
        _ = try await onA.connect(host: "127.0.0.1", port: try #require(a.port), token: phoneToken, clientName: "iPhone")
        #expect(!onA.capabilities.contains(RemoteProtocol.fleetCapability))
        #expect(a.port != nil, "a paired device keeps the listener open")
        await a.model.revokeDevice(try #require(a.model.deviceRows.first).id)
        try await eventuallyAsync("the listener to close with the last device gone") { a.port == nil }
    }

}
