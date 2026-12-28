import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A picker can point at a different Mac than the settings list. Never redirect a
/// credential or a sign-out to another host if the selected Mac goes away.
struct MuseScreen: View {
    let hostID: UUID?
    @Environment(MobileHosts.self) private var hosts
    @State private var browser = MuseVerificationBrowser()

    var body: some View {
        let store = SettingsStore.of(hosts)
        // A sign-in keeps the page on its Mac: backgrounding disconnects them all, and the first back need not be it.
        let target = hostID == nil ? store.hostConfig.signingHost(in: store.hosts, page: .muse) ?? store.harnessHost
            : store.hosts.first { $0.id == hostID }
        SettingsPageScaffold("Muse Code", store: store) {
            if let target {
                if target.supports(.harnesses), let muse = store.hostSettings.harnesses(of: target).first(where: { $0.id == "muse" }) {
                    if case .failed(let problem) = store.hostSettings.state(of: target) { SettingsFootnote(problem, tone: .failed) }
                    HarnessSwitchSection(store: store, harness: "muse", name: "Muse Code", target: target)
                    if let footnote = HarnessSupport.gapSentence(harness: muse) {
                        SettingsFootnote(footnote)
                    }
                    HostConfigBody(store: store, target: target, configPage: .muse, explanation: nil) { host in
                        if host.supports(.harnessAccounts) {
                            MuseAccounts(config: store.hostConfig, host: host, browser: browser).id(host.id)
                        } else {
                            SettingsFootnote("Update Shepherd on \(host.name) to sign in to Muse Code.")
                        }
                    }
                    HarnessOptionSections(store: store, harness: "muse", host: target)
                } else {
                    switch store.hostSettings.state(of: target) {
                    case .offline: SettingsFootnote("\(target.name) is offline.")
                    case .loading: SettingsFootnote("Reading Muse Code on \(target.name)…").shOnLongWait()
                    case .failed(let problem): SettingsFootnote(problem, tone: .failed)
                    default: SettingsFootnote("Muse Code isn’t available on \(target.name).")
                    }
                }
            } else {
                SettingsFootnote("Reconnect to the Mac that runs Muse Code.")
            }
        }
        .onChange(of: target.flatMap { store.hostConfig.progress(on: $0, page: .muse)?.phase }) { _, phase in
            if phase != .waiting { browser.close() }
        }
        // Leaving the page gives the sign-in up; going offline only replaces what the page shows.
        .onDisappear {
            browser.close()
            guard let target, store.hostConfig.progress(on: target, page: .muse) != nil else { return }
            let current = store.hosts.first { $0.id == target.id } ?? target
            Task { await store.hostConfig.cancelSignIn(on: current) }
        }
    }
}

private struct MuseAccounts: View {
    let config: ClientHostConfig
    let host: SettingsHost
    let browser: MuseVerificationBrowser
    @State private var signingIn: String?
    @State private var confirming = false
    @State private var adding = false
    @State private var key = ""
    private var account: MuseAccount { MuseAccount(host: host.name) }
    private var busy: Bool {
        let phase = config.progress(on: host, page: .muse)?.phase
        return signingIn != nil || config.busy.contains(host.id) || phase == .starting || phase == .waiting
    }

    var body: some View {
        if let rows = config.accounts(on: host, page: .muse) {
            if let subscription = rows.first(where: { $0.badge == "Subscription" }) {
                SettingsSection("Subscription") {
                    SHListCard {
                        row(subscription, detail: account.subscription(subscription)) {
                            if subscription.auth == .checkFailed {
                                retry
                            } else if subscription.isSignedIn {
                                Button("Sign out") { confirming = true }
                                    .alert("Sign out of Muse Code?", isPresented: $confirming) {
                                        Button("Sign out", role: .destructive) { perform(.signOut, for: subscription) }
                                        Button("Cancel", role: .cancel) {}
                                    } message: { Text(account.warning) }
                            } else {
                                Button("Sign in with Meta") { signingIn = subscription.id }
                            }
                        }
                    }
                    SettingsFootnote(subscription.isSignedIn ? account.warning : account.sharing)
                    MuseSignIn(config: config, host: host, browser: browser)
                }
                .task(id: signingIn) {
                    guard let provider = signingIn else { return }
                    defer { signingIn = nil }
                    let request = RemoteHostConfigRequest.harnessAccount(harness: "muse", provider: provider, action: .signIn)
                    if case .signIn(let progress) = await config.perform(request, on: host), Task.isCancelled,
                       config.progress(on: host, page: .muse)?.id == progress.id {
                        await config.cancelSignIn(on: host)
                    }
                }
            }
            if let provider = rows.first(where: { $0.badge == "API key" }) {
                SettingsSection("API keys") {
                    SHListCard {
                        row(provider, detail: MuseAccount.key(provider)) {
                            if provider.auth == .checkFailed {
                                retry
                            } else if provider.auth == .apiKey {
                                Button("Remove") { perform(.signOut, for: provider) }
                            } else if !provider.isSignedIn {
                                Button("Add API key") { adding = true }
                            }
                        }
                    }
                    if adding, provider.auth == .notSignedIn, config.canEdit(host) { keyForm(provider) }
                }
                .onDisappear { key = ""; adding = false }
            }
            if rows.isEmpty { SettingsFootnote("No Muse Code accounts available on \(host.name).") }
        } else if config.problems[host.id] != nil {
            retry.buttonStyle(.shTouchPill)
        } else {
            SettingsFootnote("Reading Muse Code accounts on \(host.name)…").shOnLongWait()
        }
    }

    private var retry: some View {
        Button("Try again") { Task { await config.refresh(.muse, on: host) } }
    }

    private func row(_ provider: HostProviderStatus, detail: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: SH.Space.s) {
            SettingsRow("Meta", subtitle: provider.problem ?? detail, subtitleTone: provider.problem == nil ? nil : .failed,
                        chevron: false, wrapsText: true)
            if config.canEdit(host) {
                action().buttonStyle(.settingsLink).disabled(busy).padding(.trailing, SH.Space.l)
            }
        }
    }

    private func keyForm(_ provider: HostProviderStatus) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.m) {
            SecureField("Meta API key", text: $key)
                .privacySensitive().textFieldStyle(SHTextFieldStyle(mono: true))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            HStack(spacing: SH.Space.l) {
                Button("Save") {
                    let value = key
                    key = ""
                    perform(.saveKey(value), for: provider)
                }
                .buttonStyle(.shTouchPill(.primary)).disabled(key.isEmpty || busy)
                Button("Cancel") { key = ""; adding = false }.buttonStyle(.shTouchPill)
            }
        }
        .padding(SH.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard(radius: SHListMetrics.cardRadius)
    }

    private func perform(_ action: HarnessAccountAction, for provider: HostProviderStatus) {
        Task {
            let request = RemoteHostConfigRequest.harnessAccount(harness: "muse", provider: provider.id, action: action)
            if await config.perform(request, on: host) != nil, case .saveKey = action { adding = false }
        }
    }
}
