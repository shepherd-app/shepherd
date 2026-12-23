import Foundation
import Observation
import ShepherdProtocol
import ShepherdRemote

/// Add a Mac on a phone or iPad: the Macs Bonjour finds, the code one of them shows (Settings ▸ Fleet ▸
/// Add a device) typed or scanned from its QR, and the pairing itself (`MobileHosts.pair`). Nothing
/// else is entered: no address, no token.
@MainActor
@Observable
final class MobilePairing {
    enum Phase: Equatable {
        case idle
        case working
        case failed(String)
        /// Paired: the names of the Macs now on this device.
        case paired([String])
    }

    var picked: String?
    var code = "" {
        didSet {
            let digits = String(code.filter(\.isNumber).prefix(FleetProtocol.codeLength))
            if digits != code { code = digits }
        }
    }
    var phase: Phase = .idle
    /// A pairing link (opened from Messages or AirDrop, or pasted): the text in its field, the Mac and code it names, and why it can't be used.
    var linkText = ""
    private(set) var link: FleetPairingLink?
    private(set) var linkProblem: String?
    /// The last scan read a QR that isn't Shepherd's.
    private(set) var scanProblem: String?
    /// A scanned QR named this Mac (`FleetProtocol.advertisedIDHash`): the code goes to it and no other.
    private(set) var expecting: String?

    @ObservationIgnored private let hosts: MobileHosts
    @ObservationIgnored private let browse: @MainActor (@escaping @Sendable ([FoundMac]) -> Void) -> () -> Void
    @ObservationIgnored private var stopBrowsing: (() -> Void)?
    private var every: [FoundMac] = []
    /// Saved Macs tried again because they showed up on the network, each once.
    @ObservationIgnored private var asked: Set<UUID> = []

    /// Where Macs are found: Bonjour. The simulator fixtures (no network to browse) replace it.
    @MainActor static var source: @MainActor (@escaping @Sendable ([FoundMac]) -> Void) -> () -> Void = MobilePairing.bonjour

    /// Called with each new model: the simulator fixtures use it to show a state (a code half entered, a refusal).
    @MainActor static var seed: (MobilePairing) -> Void = { _ in }

    init(hosts: MobileHosts, browse: (@MainActor (@escaping @Sendable ([FoundMac]) -> Void) -> () -> Void)? = nil) {
        self.hosts = hosts
        self.browse = browse ?? Self.source
    }

    /// Finds Macs by Bonjour (`FleetBrowser`) until `stop`.
    static func bonjour(_ update: @escaping @Sendable ([FoundMac]) -> Void) -> () -> Void {
        let browser = FleetBrowser()
        browser.start(update)
        return { Task { @MainActor in browser.stop() } }
    }

    func start() {
        stopBrowsing?()
        stopBrowsing = browse { [weak self] macs in
            Task { @MainActor in
                self?.every = macs
                self?.askSaved()
            }
        }
    }

    func stop() {
        stopBrowsing?()
        stopBrowsing = nil
        every = []
        asked = []
        expecting = nil
        scanProblem = nil
        link = nil
        linkText = ""
        linkProblem = nil
    }

    /// The Macs found on this network that this device can pair with: not one it already holds (by id, or any route it has for it),
    /// unless that Mac no longer accepts this device or a scanned QR names it. It reads each host's last failure, so a refusal that
    /// arrives while the screen is up lists the Mac.
    var found: [FoundMac] {
        let held = hosts.hosts.filter { !Self.needsPairing($0) }
        return every.filter { mac in
            (expecting != nil && mac.idHash == expecting) || !held.contains { Self.isSame($0, mac) }
        }
    }

    /// The Mac refused what this device holds for it: only a new code gets it back.
    private static func needsPairing(_ host: MobileHost) -> Bool {
        switch host.lastFailure?.kind {
        case .sharedTokenRetired?, .tokenRefused?, .tokenMissing?: true
        default: false
        }
    }

    private static func isSame(_ host: MobileHost, _ mac: FoundMac) -> Bool {
        if let fleetID = host.fleetID, mac.idHash == FleetProtocol.advertisedIDHash(fleetID) { return true }
        return host.record.routes.contains { $0.host == mac.address && $0.port == mac.port }
    }

    /// A saved Mac that is down but on the network is tried now, not at the end of its backoff: a Mac that revoked this device stops
    /// listening when it was its last one, so its refusal is heard only once it shows a code.
    private func askSaved() {
        guard hosts.foreground else { return }
        for host in hosts.hosts where !asked.contains(host.id) && host.phase != .connected && host.phase != .connecting && !Self.needsPairing(host) {
            guard every.contains(where: { Self.isSame(host, $0) }) else { continue }
            asked.insert(host.id)
            hosts.retry(host.id)
        }
    }

    /// The Mac the code will go to: the one a QR named (nil until it is found), else the one chosen, or the only one found.
    var mac: FoundMac? {
        let found = found
        if let expecting { return found.first { $0.idHash == expecting } }
        return found.first { $0.id == picked } ?? (found.count == 1 ? found.first : nil)
    }

    /// A QR was scanned and its Mac has not been found.
    var awaitingScanned: Bool { expecting != nil && link == nil && mac == nil }

    /// A row the person tapped: choosing another Mac than a scanned one forgets the scan's.
    func pick(_ mac: FoundMac) {
        picked = mac.id
        if mac.idHash != expecting { expecting = nil }
    }

    var ready: Bool { (link != nil || mac != nil) && code.count == FleetProtocol.codeLength && phase != .working }

    /// The Mac's name for "Add …": the link's, else the one chosen.
    var macName: String? { link?.name ?? mac?.name }

    /// A link opened from outside the app fills in the link field.
    func takeIncomingLink() {
        guard let text = hosts.incomingPairingLink else { return }
        hosts.incomingPairingLink = nil
        read(link: text)
    }

    /// Reads the text of the link field. A pairing link for a device (Add a device on a Mac) of any edition names the Mac and its code;
    /// anything else says why it can't be used.
    func read(link text: String) {
        linkText = text
        link = nil
        linkProblem = nil
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch FleetPairingLink.readAnyEdition(text) {
        case .link(let read):
            if read.isExpired(at: Date()) {
                linkProblem = "That link has expired. Open Add a device on the Mac for a new one."
            } else if read.purpose == .join {
                linkProblem = "That link adds a Mac to a fleet. On this device, use the link under Add a device on the Mac."
            } else {
                link = read
                code = read.code
                picked = nil
                expecting = nil
            }
        case .malformed: linkProblem = "That isn't a pairing link Shepherd can read. Ask the Mac for a new one."
        case .otherEdition, .notALink: linkProblem = "That isn't a pairing link. It starts with shepherd://fleet/join."
        }
    }

    /// A scanned QR: its code is entered and the Mac it names is chosen. False for any other QR.
    @discardableResult
    func take(scanned text: String) -> Bool {
        guard let scanned = FleetProtocol.parsePairLink(text) else {
            scanProblem = "That isn't a Shepherd code."
            return false
        }
        scanProblem = nil
        link = nil
        linkText = ""
        linkProblem = nil
        code = scanned.code
        expecting = scanned.advertisedID
        if let named = found.first(where: { $0.idHash == scanned.advertisedID }) { picked = named.id }
        return true
    }

    func pair() async {
        guard ready else { return }
        phase = .working
        do {
            let ids: [UUID]
            if let link {
                ids = try await pair(over: link)
            } else if let mac, let address = mac.address, let port = mac.port {
                ids = try await hosts.pair(address: address, port: port, code: code, expecting: expecting)
            } else {
                phase = .idle
                return
            }
            phase = .paired(ids.compactMap { hosts.host($0)?.name })
            code = ""
            expecting = nil
            link = nil
            linkText = ""
        } catch {
            phase = .failed(Self.words(error))
        }
    }

    /// Pairs over the first of the link's routes that answers as the Mac it names (checked before the code is sent). A Mac that answers
    /// and says no (a wrong code, an expired one) ends it: another route says the same.
    private func pair(over link: FleetPairingLink) async throws -> [UUID] {
        var failure: Error = RemoteHostClientError.timeout
        for route in link.routes {
            do {
                return try await hosts.pair(address: route.host, port: link.port, code: code, expectingID: link.hostID)
            } catch RemoteHostClientError.rejected(let reason, let message) where reason != FleetProtocol.Code.wrongHost {
                throw RemoteHostClientError.rejected(code: reason, message: message)
            } catch {
                failure = error
            }
        }
        throw failure
    }

    /// A refusal's own sentence (a Mac writes them for people), or why nothing answered.
    static func words(_ error: Error) -> String {
        guard let error = error as? RemoteHostClientError else { return "Couldn't pair. Try again." }
        switch error {
        case .rejected(_, let message): return message
        case .timeout, .disconnected, .resolveFailed, .system:
            return "Couldn't reach that Mac. Check that Shepherd is open on it and that it is on this network."
        case .outcomeUnknown(let message): return message
        }
    }
}
