import Foundation
import Observation
import ShepherdProtocol
import ShepherdSessions

struct HarnessInstallState: Equatable {
    var version: String?
    var previous: String?
    var available: String?
    var bytes: Int?
    var notes: String?
    var busy = false
    var error: String?
    var automatic = true
}

@MainActor @Observable final class HarnessManager {
    static let shared: HarnessManager? = {
        #if SHEPHERD_MANAGED_ENGINES
        guard Bundle.main.bundleIdentifier == "com.bailycase.shepherd.dev" else { return nil }
        let environment = ProcessInfo.processInfo.environment
        return HarnessManager(root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses"),
                              catalog: environment["SHEPHERD_TEST_CATALOG"].flatMap(URL.init(string:)),
                              key: environment["SHEPHERD_TEST_CATALOG_KEY"].flatMap { Data(base64Encoded: $0) })
        #else
        return nil
        #endif
    }()

    /// Standard builds still bundle Pi and Kestrel. Only Claude uses the runtime store there.
    static let claudeManager = shared ?? HarnessManager(
        root: ShepherdPaths.supportDirectory().appendingPathComponent("harnesses"), catalog: nil, key: nil, claudeOnly: true)

    private let catalogIDs: [String]
    private let store: HarnessRuntimeStore
    private let installer: HarnessInstaller
    private let defaults: UserDefaults
    private let orderKey: String
    private(set) var installOrder: [String] = []

    func preferred(in enabled: [String]) -> String? {
        installOrder.first { enabled.contains($0) && state($0).version != nil }
    }

    func remember(_ id: String) {
        if !installOrder.contains(id) { installOrder.append(id) }
        defaults.set(installOrder, forKey: orderKey)
    }
    private var states: [String: HarnessInstallState] = [:]
    private var releases: [String: HarnessRelease] = [:]
    private var checking = false
    private let configured: Bool
    private let changed: @MainActor (String, Bool?) -> Void

    init(root: URL, catalog: URL?, key: Data?, defaults: UserDefaults = .standard, claudeOnly: Bool = false,
         changed: @escaping @MainActor (String, Bool?) -> Void = { id, enabled in
             if let enabled { AppSettings.shared.harnesses[id] = enabled }
             DistributedNotificationCenter.default().postNotificationName(.init("Shepherd.harnessInstallationChanged"),
                 object: ShepherdPaths.supportDirectory().path, userInfo: nil, deliverImmediately: true)
         }) {
        self.defaults = defaults
        orderKey = "shepherd.harness.installOrder." + root.standardizedFileURL.path
        self.changed = changed
        catalogIDs = claudeOnly ? [] : ["pi", "kestrel"]
        configured = !claudeOnly && catalog != nil && key?.count == 32
        store = HarnessRuntimeStore(root: root)
        installer = HarnessInstaller(root: root, catalog: catalog ?? root, key: key ?? Data())
        let ids = catalogIDs + ["claude"]
        for id in ids { readInstallation(id) }
        let installed = ids.filter { state($0).version != nil }
        installOrder = (defaults.stringArray(forKey: orderKey) ?? []).filter(installed.contains)
        for id in installed where !installOrder.contains(id) { installOrder.append(id) }
    }

    func state(_ id: String) -> HarnessInstallState { states[id] ?? .init() }

    private func readInstallation(_ id: String) {
        var next = state(id)
        next.version = store.active(id)?.lastPathComponent
        next.previous = store.previous(id).flatMap { url in
            let candidate = url.lastPathComponent
            guard let current = next.version, current.compare(candidate, options: .numeric) == .orderedDescending else { return nil }
            return candidate
        }
        if id == "claude" {
            next.available = ClaudeRelease.version
            next.bytes = ClaudeRelease.bytes
            next.automatic = false
        } else {
            next.automatic = defaults.object(forKey: "harness.automatic.\(id)") as? Bool ?? true
        }
        states[id] = next
    }

    func setAutomatic(_ enabled: Bool, for id: String) {
        guard id != "claude" else { return }
        defaults.set(enabled, forKey: "harness.automatic.\(id)")
        states[id]?.automatic = enabled
    }

    func refresh() { check(automatic: false) }

    func start() {
        check(automatic: true)
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check(automatic: true) }
        }
    }

    private func check(automatic: Bool) {
        readInstallation("claude")
        guard !checking else { return }
        guard configured else {
            for id in catalogIDs { states[id]?.error = "Connect the private test catalog to install or update." }
            return
        }
        checking = true
        Task {
            defer { checking = false }
            do {
                let catalog = try await installer.check()
                releases = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
                for id in catalogIDs {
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
        guard let version = state(id).available else { refresh(); return }
        if let current = state(id).version, current.compare(version, options: .numeric) == .orderedDescending {
            states[id]?.error = "Only an older version is available. Use Roll back instead."
            return
        }
        // Requests can finish in a different order from the clicks.
        if state(id).version == nil, !installOrder.contains(id) { installOrder.append(id) }
        if id == "claude" {
            perform(id) { try await self.installer.installClaude() }
        } else if let release = releases[id] {
            perform(id) { try await self.installer.install(release) }
        }
    }

    func rollback(_ id: String) {
        perform(id) {
            try await self.installer.rollback(id)
            self.setAutomatic(false, for: id)
        }
    }

    func uninstall(_ id: String) { perform(id) { try await self.installer.uninstall(id) } }

    private func perform(_ id: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard let before = states[id], !before.busy else { return }
        states[id]?.busy = true
        states[id]?.error = nil
        Task {
            defer { states[id]?.busy = false }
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
