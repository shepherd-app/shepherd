import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Settings ▸ Antigravity on iPhone and iPad: the Mac's Antigravity, its switch and its sign-in. A picker can point at a
/// different Mac than the settings list, so this stays on that Mac.
struct AntigravityScreen: View {
    let hostID: UUID?
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        let target = hostID == nil ? store.harnessHost : store.hosts.first { $0.id == hostID }
        SettingsPageScaffold("Antigravity", store: store) {
            if let target {
                if target.supports(.harnesses), let harness = store.hostSettings.harnesses(of: target).first(where: { $0.id == "antigravity" }) {
                    if case .failed(let problem) = store.hostSettings.state(of: target) { SettingsFootnote(problem, tone: .failed) }
                    HostConfigBody(store: store, target: target, configPage: .antigravity, explanation: nil) { host in
                        AntigravityRows(store: store, harness: harness, host: host)
                    }
                } else {
                    switch store.hostSettings.state(of: target) {
                    case .offline: SettingsFootnote("\(target.name) is offline.")
                    case .loading: SettingsFootnote("Reading Antigravity on \(target.name)…").shOnLongWait()
                    case .failed(let problem): SettingsFootnote(problem, tone: .failed)
                    default: SettingsFootnote("Antigravity isn’t available on \(target.name).")
                    }
                }
            } else {
                SettingsFootnote("Reconnect to the Mac that runs Antigravity.")
            }
        }
        // The host's switch row follows agy, and only an accounts change says agy did.
        .task(id: target.flatMap { store.mobileHost($0.id)?.modelCatalogID }) {
            if let target, target.isConnected { await store.hostSettings.refresh(target) }
        }
    }
}

private struct AntigravityRows: View {
    let store: SettingsStore
    let harness: HostSettings.Harness
    let host: SettingsHost

    var body: some View {
        let config = store.hostConfig
        let state = AntigravityPresentation(account: config.accounts(on: host, page: .antigravity)?.first, harness: harness, host: host.name,
                                            saysInstalled: false)
        let checking = config.busy.contains(host.id)
        if state.isMissing {
            HarnessSwitchSection(store: store, harness: harness.id, name: harness.name, target: host)
        } else {
            rows(config: config, state: state, checking: checking)
        }
    }

    private func rows(config: ClientHostConfig, state: AntigravityPresentation, checking: Bool) -> some View {
        let editable = host.serves(RemoteProtocol.harnessAccountsCapability) && config.canEdit(host)
        return VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            HostSignInPanel(config: config, host: host, page: .antigravity, codePrompt: "Paste the code Google’s page shows.")
            SHListCard {
                if state.offersSwitch {
                    SettingsSwitchRow(harness.name, note: state.status, isOn: harness.on) { on in
                        store.hostSettings.post(.harness(id: harness.id, on: on), on: host)
                    }
                    .disabled(!host.serves(RemoteProtocol.harnessesCapability) || store.hostSettings.settings(of: host) == nil)
                } else {
                    SettingsRow(harness.name, subtitle: state.status, subtitleTone: state.statusFailed ? .failed : nil, chevron: false, wrapsText: true)
                }
                if let signIn = state.signIn {
                    HStack(spacing: SH.Space.s) {
                        SettingsRow("Google", subtitle: signIn, subtitleTone: state.signInFailed ? .failed : nil, chevron: false, wrapsText: true)
                        if editable, state.offersSignIn {
                            Button("Sign in") {
                                Task { await config.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .signIn), on: host) }
                            }
                            .buttonStyle(.settingsLink)
                            .fixedSize()
                            .disabled(checking)
                            .accessibilityLabel("Sign in to Google")
                            .padding(.trailing, SH.Space.l)
                        }
                    }
                }
            }
            if state.offersSwitch { SettingsFootnote("Existing threads keep working when disabled.") }
            if let problem = store.hostSettings.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { store.hostSettings.dismissProblem() }.buttonStyle(.shTouchPill)
                }
            }
            if !host.supports(.harnessAccounts) {
                SettingsFootnote("Update Shepherd on \(host.name) to check Antigravity.")
            } else if editable, state.offersCheck {
                HStack(spacing: SH.Space.l) {
                    Button("Check again") {
                        Task {
                            await config.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .check), on: host)
                            await store.hostSettings.refresh(host)
                        }
                    }
                    .buttonStyle(.settingsLink(.dim))
                    .disabled(checking)
                    if checking { SHBusyLabel("Checking…") }
                }
                .padding(.horizontal, SH.Space.xs)
            }
            ForEach(store.asksFirst("antigravity", on: host).map(AntigravityPresentation.access(asks:)) ?? [], id: \.self) { SettingsFootnote($0) }
            if let gap = HarnessSupport.gapSentence(harness: harness) { SettingsFootnote(gap) }
            HarnessOptionSections(store: store, harness: "antigravity", host: host)
        }
    }
}
