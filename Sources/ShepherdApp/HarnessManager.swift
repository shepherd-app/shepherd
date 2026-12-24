import Foundation
import Observation
import ShepherdProtocol
import ShepherdSessions

struct HarnessInstallState: Equatable {
    enum Activity: String { case installing = "Installing", updating = "Updating", removing = "Removing", rollingBack = "Rolling back" }

    var version: String?
    var previous: String?
    var available: String?
    var bytes: Int?
    var notes: String?
    var activity: Activity?
    var error: String?
    var automatic = true
    var busy: Bool { activity != nil }

    /// The words that stand where the button was while the installation changes.
    func busyTitle(_ name: String) -> String? { activity.map { "\($0.rawValue) \(name)…" } }
}

@MainActor @Observable final class HarnessManager {
    private let runtimeIDs: [String]
    var managesPi: Bool { manages("pi") }
    func manages(_ id: String) -> Bool { runtimeIDs.contains(id) }
    static let shared: HarnessManager? = {
        #if SHEPHERD_MANAGED_ENGINES
        guard Bundle.main.bundleIdentifier == "com.bailycase.shepherd.dev" else { return nil }
        let environment = ProcessInfo.processInfo.environment
        return HarnessManager(root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses"),
                              catalog: environment["SHEPHERD_TEST_CATALOG"].flatMap(URL.init(string:)),
                              key: environment["SHEPHERD_TEST_CATALOG_KEY"].flatMap { Data(base64Encoded: $0) }, directMuse: true)
        #else
        guard MuseAccounts.supportsApp(Bundle.main.bundleIdentifier) else { return nil }
        return HarnessManager(root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses"),
                              catalog: nil, key: nil, directMuse: true, bundled: true)
        #endif
    }()

    private let store: HarnessRuntimeStore
    private let installer: HarnessInstaller
    private let defaults: UserDefaults
    private let orderKey: String
    private(set) var installOrder: [String] = []

    func preferred(in enabled: [String]) -> String? {
        installOrder.first { enabled.contains($0) && state($0).version != nil }
            ?? enabled.first { !manages($0) }
    }

    func remember(_ id: String) {
        if !installOrder.contains(id) { installOrder.append(id) }
        defaults.set(installOrder, forKey: orderKey)
    }
    private var states: [String: HarnessInstallState] = [:]
    private var releases: [String: HarnessRelease] = [:]
    /// What each of `makers` offered when last asked. Only Anthropic gives its download's size.
    private var latest: [String: (version: String, bytes: Int?)] = [:]
    private var checking = false
    private let configured: Bool
    let directMuse: Bool
    private let changed: @MainActor (String, Bool?) -> Void

    init(root: URL, catalog: URL?, key: Data?, directMuse: Bool = false, bundled: Bool = false,
         defaults: UserDefaults = .standard, claudeOnly: Bool = false, installer: HarnessInstaller? = nil,
         changed: @escaping @MainActor (String, Bool?) -> Void = { id, enabled in
             if let enabled { AppSettings.shared.harnesses[id] = enabled }
             DistributedNotificationCenter.default().postNotificationName(.init("Shepherd.harnessInstallationChanged"),
                 object: ShepherdPaths.supportDirectory().path, userInfo: nil, deliverImmediately: true)
         }) {
        runtimeIDs = claudeOnly ? ["claude"] : bundled ? ["muse", "claude", "codex", "antigravity"] : ["pi", "kestrel", "muse", "claude", "codex", "antigravity"]
        self.defaults = defaults
        self.directMuse = directMuse
        orderKey = "shepherd.harness.installOrder." + root.standardizedFileURL.path
        self.changed = changed
        configured = catalog != nil && key?.count == 32
        store = HarnessRuntimeStore(root: root)
        self.installer = installer ?? HarnessInstaller(root: root, catalog: catalog ?? root, key: key ?? Data())
        for id in runtimeIDs { readInstallation(id) }
        let installed = runtimeIDs.filter { state($0).version != nil }
        installOrder = (defaults.stringArray(forKey: orderKey) ?? []).filter(installed.contains)
        for id in installed where !installOrder.contains(id) { installOrder.append(id) }
    }

    func state(_ id: String) -> HarnessInstallState { states[id] ?? .init() }

    /// The harnesses downloaded from their maker's latest channel, where an update stays a click.
    static let makers = ["claude": (name: "Claude Code", maker: "Anthropic"), "codex": (name: "Codex", maker: "OpenAI"),
                         "antigravity": (name: "Antigravity", maker: "Google")]
    static func updatesByClick(_ id: String) -> Bool { makers[id] != nil }

    private func readInstallation(_ id: String) {
        var next = state(id)
        next.version = store.active(id)?.lastPathComponent
        next.previous = store.previous(id).flatMap { url in
            let candidate = url.lastPathComponent
            guard let current = next.version, current.compare(candidate, options: .numeric) == .orderedDescending else { return nil }
            return candidate
        }
        if Self.updatesByClick(id) {
            // Filled by `check`.
            next.available = latest[id]?.version
            next.bytes = latest[id]?.bytes
            next.automatic = false
        } else {
            next.automatic = defaults.object(forKey: "harness.automatic.\(id)") as? Bool ?? true
        }
        states[id] = next
    }

    func setAutomatic(_ enabled: Bool, for id: String) {
        guard !Self.updatesByClick(id) else { return }
        defaults.set(enabled, forKey: "harness.automatic.\(id)")
        states[id]?.automatic = enabled
    }

    func refresh() { check(automatic: false) }

    /// Opening Settings or onboarding must not contact a maker before an explicit install.
    var checksMuseUpdates: Bool { directMuse && state("muse").version != nil }

    func canInstall(_ id: String) -> Bool {
        (id == "muse" && directMuse) || (Self.updatesByClick(id) && runtimeIDs.contains(id)) || state(id).available != nil
    }

    func start() {
        check(automatic: true)
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check(automatic: true) }
        }
    }

    private func check(automatic: Bool) {
        guard !checking else { return }
        for id in runtimeIDs where Self.updatesByClick(id) { readInstallation(id) }
        let catalogIDs = runtimeIDs.filter { $0 == "pi" || $0 == "kestrel" }
        if !configured {
            for id in catalogIDs { states[id]?.error = "Connect the private test catalog to install or update." }
        }
        checking = true
        Task {
            defer { checking = false }
            // Like Muse: no request to a maker until its harness is installed.
            for id in runtimeIDs where state(id).version != nil {
                guard let (name, maker) = Self.makers[id] else { continue }
                do {
                    _ = try await askMaker(id)
                    readInstallation(id)
                    states[id]?.error = nil
                } catch { states[id]?.error = "Couldn’t check \(maker) for \(name) releases. \(error.localizedDescription)" }
            }
            if checksMuseUpdates {
                do {
                    let release = try await installer.museRelease()
                    releases["muse"] = release
                    readInstallation("muse")
                    states["muse"]?.available = release.version
                    states["muse"]?.notes = release.notes
                    states["muse"]?.bytes = release.bytes
                    states["muse"]?.error = nil
                    let status = state("muse")
                    if automatic, status.automatic, let version = status.version,
                       release.version.compare(version, options: .numeric) == .orderedDescending { install("muse") }
                } catch { states["muse"]?.error = error.localizedDescription }
            }
            guard configured, !catalogIDs.isEmpty else { return }
            do {
                let catalog = try await installer.check()
                for id in catalogIDs {
                    releases[id] = catalog.first { $0.id == id }
                    readInstallation(id)
                    let release = releases[id]
                    states[id]?.available = release?.version
                    states[id]?.bytes = release?.bytes
                    states[id]?.notes = release?.notes
                    states[id]?.error = release == nil ? "No compatible release in this catalog." : nil
                    let status = state(id)
                    if automatic, status.automatic, let version = status.version, let release,
                       release.version.compare(version, options: .numeric) == .orderedDescending { install(id) }
                }
            } catch {
                for id in catalogIDs { states[id]?.error = error.localizedDescription }
            }
        }
    }

    func install(_ id: String) {
        if id == "muse", directMuse, state(id).version == nil {
            if !installOrder.contains(id) { installOrder.append(id) }
            perform(id, .installing) {
                let release = try await self.installer.museRelease()
                try await self.installer.install(release)
                self.releases[id] = release
                self.states[id]?.available = release.version
                self.states[id]?.notes = release.notes
                self.states[id]?.bytes = release.bytes
            }
            return
        }
        if Self.updatesByClick(id), state(id).version == nil {
            if !installOrder.contains(id) { installOrder.append(id) }
            perform(id, .installing) { try await self.installLatest(id) }
            return
        }
        guard let version = state(id).available else { refresh(); return }
        if let current = state(id).version, current.compare(version, options: .numeric) == .orderedDescending {
            states[id]?.error = "Only an older version is available. Use Roll back instead."
            return
        }
        // Requests can finish in a different order from the clicks.
        if state(id).version == nil, !installOrder.contains(id) { installOrder.append(id) }
        // Reinstall offers the version already on disk.
        let activity: HarnessInstallState.Activity = [nil, version].contains(state(id).version) ? .installing : .updating
        if Self.updatesByClick(id) {
            perform(id, activity) { try await self.installLatest(id) }
        } else if let release = releases[id] {
            perform(id, activity) { try await self.installer.install(release) }
        }
    }

    /// Re-read the channel so a click installs what the maker publishes now.
    private func installLatest(_ id: String) async throws { try await askMaker(id)() }

    /// Reads the maker's channel into `latest`, and answers with what installs that release.
    private func askMaker(_ id: String) async throws -> () async throws -> Void {
        let installer = installer
        switch id {
        case "antigravity":
            let release = try await installer.antigravityRelease()
            latest[id] = (release.version, nil)
            return { try await installer.installAntigravity(release) }
        case "codex":
            let release = try await installer.codexRelease()
            latest[id] = (release.version, nil)
            return { try await installer.installCodex(release) }
        default:
            let release = try await ClaudeRelease.latest()
            latest[id] = (release.version, release.bytes)
            return { try await installer.installClaude(release) }
        }
    }

    func rollback(_ id: String) {
        perform(id, .rollingBack) {
            try await self.installer.rollback(id)
            self.setAutomatic(false, for: id)
        }
    }

    func uninstall(_ id: String) { perform(id, .removing) { try await self.installer.uninstall(id) } }

    private func perform(_ id: String, _ activity: HarnessInstallState.Activity, _ operation: @escaping @MainActor () async throws -> Void) {
        guard let before = states[id], !before.busy else { return }
        states[id]?.activity = activity
        states[id]?.error = nil
        Task {
            defer { states[id]?.activity = nil }
            do {
                try await operation()
                readInstallation(id)
                let installed = state(id).version != nil
                if installed { remember(id) }
                else {
                    installOrder.removeAll { $0 == id }
                    defaults.set(installOrder, forKey: orderKey)
                }
                changed(id, installed == (before.version != nil) ? nil : installed)
            } catch {
                if before.version == nil { installOrder.removeAll { $0 == id } }
                states[id]?.error = error.localizedDescription
            }
        }
    }
}
