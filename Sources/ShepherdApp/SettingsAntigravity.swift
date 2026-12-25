import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI
import SwiftUI

/// Settings ▸ Antigravity: installing it on this Mac, its switch, and whether agy says it is signed in.
struct AntigravitySettings: View {
    let vm: ShepherdViewModel
    @State private var signingIn: HostProviderStatus?
    /// Another Mac's Ask before acting, once it has said.
    @State private var remoteAsks: Bool?
    private var config: ClientHostConfig { vm.harnessAccountConfig }

    private var host: SettingsHost? {
        if let id = vm.harnessSettingsHostID {
            guard let remote = vm.remoteHosts.connections.first(where: { $0.id == id }) else { return nil }
            return SettingsHost(id: id, name: remote.config.name, client: remote.settingsClient, capabilities: remote.capabilities)
        }
        guard let local = vm.localHost else { return nil }
        return SettingsHost(id: local.id, name: "This Mac", client: local.settingsClient, capabilities: local.capabilities)
    }

    var body: some View {
        let target = host
        let remote = vm.harnessSettingsHostID != nil
        let supported = target.map { config.canRead($0) && config.canEdit($0) && $0.supports(.harnessAccounts) }
        // Another Mac's switch is its own; this page reads only its account.
        let row = remote ? nil : vm.settings.harnessRows.first { $0.id == "antigravity" }
        let account = target.flatMap { config.accounts(on: $0, page: .antigravity)?.first }
        let away = "Reconnect to that Mac to manage Antigravity."
        let blocked: String? = target?.isConnected != true ? remote ? away : "Waiting for Shepherd’s background service…"
            : supported != true ? "Restart Shepherd’s background service to check Antigravity." : nil
        let manager = remote ? nil : vm.settings.harnessManager.flatMap { $0.manages("antigravity") ? $0 : nil }
        let version = manager?.state("antigravity").version
        SettingsPage(title: remote ? "Antigravity on \(target?.name ?? "another Mac")" : "Antigravity") {
            // What that Mac listed before stays, blocked, while it reconnects.
            if remote, target?.isConnected != true, account == nil {
                SHInlineProblem(away)
            } else if remote, target?.isConnected == true, supported == false, let target {
                SHInlineProblem("Update Shepherd on \(target.name) to manage Antigravity.")
            } else {
                if let manager { HarnessInstallationCard(manager: manager, settings: vm.settings, id: "antigravity") }
                if blocked == nil, signingIn == nil, let target, let problem = config.problems[target.id] { SHInlineProblem(problem) }
                AntigravityCard(state: AntigravityPresentation(account: account, harness: row,
                                                               host: remote ? target?.name ?? "that Mac" : AntigravityPresentation.thisMac),
                                checking: target.map { config.busy.contains($0.id) } ?? false,
                                blocked: blocked,
                                installation: manager.map { _ in version != nil },
                                asks: remote ? remoteAsks : HarnessSettings.asksFirst("antigravity", in: vm.settings.harnessOptions),
                                startSignIn: { signingIn = account },
                                setOn: { vm.settings.harnesses["antigravity"] = $0 },
                                checkAgain: { if let target { Task { await vm.checkAntigravity(on: target, remote: remote) } } })
                // Another Mac's settings are changed there, or from a phone.
                if !remote { HarnessOptionGroups(settings: vm.settings, harness: "antigravity") }
            }
        }
        .task(id: remote && target?.isConnected == true ? target?.id : nil) {
            remoteAsks = nil
            guard remote else { return }
            remoteAsks = await target?.asksFirst("antigravity")
        }
        .task(id: Load(serves: target?.isConnected == true ? supported : nil, version: version, revision: vm.harnessAccountsRevision)) {
            guard let target, target.isConnected, supported == true else { return }
            await config.refresh(.antigravity, on: target)
        }
        .sheet(item: $signingIn) { provider in
            if let target {
                HarnessLoginSheet(host: target, config: config, provider: provider, engine: .antigravity, remoteName: remote ? target.name : nil)
            }
        }
    }

    private struct Load: Equatable {
        var serves: Bool?
        var version: String?
        var revision: Int
    }
}

extension ShepherdViewModel {
    /// Check again, on the Antigravity page and in setup.
    func checkAntigravity(on host: SettingsHost, remote: Bool = false) async {
        await harnessAccountConfig.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .check), on: host)
        // This app keeps its own look at agy, which its switch and pickers follow.
        if !remote { await settings.look(at: AntigravityDiscovery.shared, force: true) }
    }
}

/// The page's account group and what it says under it.
struct AntigravityCard: View {
    let state: AntigravityPresentation
    var checking = false
    /// Why the host can't look at agy now; nil when it can.
    var blocked: String?
    /// Whether it is installed, where the installation card above has its version and switch; nil where there is no card.
    var installation: Bool?
    /// Ask before acting is on; nil while another Mac hasn't said, and then nothing is claimed about access.
    var asks: Bool? = false
    var startSignIn: () -> Void = {}
    var setOn: (Bool) -> Void = { _ in }
    var checkAgain: () -> Void = {}

    var body: some View {
        if installation != false { group }
        if let blocked, installation != false { SHInlineProblem(blocked).accessibilityLabel(Text(blocked)) }
        VStack(alignment: .leading, spacing: SH.Space.s) {
            ForEach(asks.map(AntigravityPresentation.access(asks:)) ?? [], id: \.self) { SettingsNote(text: $0) }
            if let gap = HarnessSupport.gapSentence(harness: .init(id: "antigravity", name: "Antigravity", note: "", on: true)) {
                SettingsNote(text: gap)
            }
        }
        .padding(.horizontal, SH.Space.xs)
    }

    private var group: some View {
        SettingsGroup(title: "", footnote: installation == nil && state.offersSwitch ? "Existing threads keep working when disabled." : nil) {
            if installation == true {
                if state.statusFailed { SubscriptionSettingsRow(name: "Antigravity", detail: "", problem: state.status) { EmptyView() } }
            } else if let account = state.account, account.detail == nil {
                // Why no thread can run is a sentence, and SettingsRow would cut it short in a narrow window.
                SubscriptionSettingsRow(name: "Antigravity", detail: state.statusFailed ? "" : state.status,
                                        problem: state.statusFailed ? state.status : nil) { EmptyView() }
            } else {
                SettingsRow(title: "Antigravity", subtitle: state.status) {
                    if state.offersSwitch, let row = state.harness {
                        SettingsSwitch(label: row.name, isOn: Binding(get: { row.on }, set: { setOn($0) }))
                    }
                }
            }
            if let signIn = state.signIn {
                SubscriptionSettingsRow(name: "Google", detail: state.signInFailed ? "" : signIn,
                                        problem: state.signInFailed ? signIn : nil) {
                    if state.offersSignIn {
                        Button("Sign in with Google", action: startSignIn).buttonStyle(.sh(.bold, size: .s))
                            .disabled(checking || blocked != nil)
                            .accessibilityHint("Sign in to Google for Antigravity")
                    }
                }
            }
            if state.offersCheck {
                SettingsActionRow {
                    if checking { SHBusyLabel("Checking…") }
                } actions: {
                    Button("Check again", action: checkAgain)
                        .buttonStyle(.sh(.secondary, size: .s))
                        .disabled(checking || blocked != nil)
                }
            }
        }
    }
}
