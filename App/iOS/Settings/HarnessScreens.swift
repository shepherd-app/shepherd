import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Settings ▸ Harnesses on iPhone, iPad and iPhone Duo (HarnessRailPhone, HarnessRailPhoneKestrel and the Mac's Pi and Kestrel
// pages): one page per harness, each with its switch (`harnesses.v1`), then the accounts that harness runs on. Pi's are the host's
// providers (`hostInventory.v1`); Kestrel's are its own store (`harnessAccounts.v1`), so signing in to one never signs in to the other.
// A host that predates `harnesses.v1` keeps providers on Models but can still offer Pi's instruction file.

extension SettingsStore {
    /// Some host offers harnesses (`harnesses.v1`), connected or not: the list shows Harnesses, and Models leaves the providers to Pi.
    var showsHarnesses: Bool { hosts.contains { $0.supports(.harnesses) } }

    var showsPi: Bool { showsHarnesses || hosts.contains { $0.supports(.instructions) } }

    var showsMuse: Bool { settingsHost?.supports(.harnesses) == true && harness("muse") != nil }

    var showsAntigravity: Bool { settingsHost?.supports(.harnesses) == true && harness("antigravity") != nil }

    /// The host whose settings these pages change offers harnesses: Agents and Tools keep Shepherd's own settings and pi's are on
    /// Pi. A settings host that predates `harnesses.v1` keeps the old layout, pi's settings on Agents and Tools.
    var harnessLayout: Bool { settingsHost.map { $0.supports(.harnesses) } ?? showsHarnesses }

    /// The described rows the settings host's pages draw now; every one until its settings are read.
    var catalogShown: SettingsCatalog.Shown {
        guard let host = settingsHost, let settings else { return .everything }
        return SettingsCatalog.Shown(settings, on: host)
    }

    /// The settings host's own entry for a harness, once its settings are read.
    func harness(_ id: String) -> HostSettings.Harness? { settings?.harnesses.first { $0.id == id } }

    /// A harness's value on the list: "On" or "Off", once a host says.
    func harnessValue(_ id: String) -> String? { harness(id).map { $0.on ? "On" : "Off" } }
}

/// Settings ▸ Pi (SplitPhonePi): everything that is pi's own. Its switch, the host's providers, keys and custom providers
/// (Subscription usage ends Subscriptions), its extensions, its / menu, its system prompt addendum, context and tools, and its
/// native subagents.
struct PiScreen: View {
    @Environment(MobileHosts.self) private var hosts
    static let extensionsID = "settings.pi.extensions"

    var body: some View {
        let store = SettingsStore.of(hosts)
        ScrollViewReader { proxy in
            SettingsPageScaffold(SettingsPage.pi.title, store: store) {
                HarnessSwitchSection(store: store, harness: "pi", name: "Pi")
                // The Mac's order: the addendum follows Slash commands.
                if !store.harnessLayout { InstructionsFileSection(store: store, file: .appendSystem) }
                if store.harnessLayout {
                    ProviderSections(store: store, onPi: true) {
                        // Providers come from extensions, further down this page.
                        withSHAnimation(.scroll) { proxy.scrollTo(Self.extensionsID, anchor: .top) }
                    }
                    PiExtensionSections(store: store).id(Self.extensionsID)
                    SlashCommandsLinkSection(store: store)
                    InstructionsFileSection(store: store, file: .appendSystem)
                    HostSettingsSections(store: store, groups: [.context, .subagents])
                } else if store.showsHarnesses {
                    // A settings host that predates harnesses keeps pi's extensions and switches on Tools and Agents.
                    ProviderSections(store: store)
                }
            }
        }
    }
}

/// A harness's switch, then its subscriptions and API keys.
struct HarnessAccountScreen: View {
    let engine: AgentEngine
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        let name = HarnessModelPicker.name(of: engine)
        // As on MuseScreen: a sign-in keeps the page on its Mac while the browser has the phone.
        let target = store.hostConfig.signingHost(in: store.hosts, page: .accounts(for: engine)) ?? store.settingsHost
        SettingsPageScaffold(name, store: store) {
            HarnessSwitchSection(store: store, harness: engine.rawValue, name: name, target: target)
            if let entry = target.flatMap({ store.hostSettings.settings(of: $0) })?.harnesses.first(where: { $0.id == engine.rawValue }), entry.installed != false {
                HarnessAccountSections(store: store, target: target, engine: engine)
                if let footnote = HarnessSupport.gapSentence(harness: entry) { SettingsFootnote(footnote) }
            }
        }
    }
}

/// A harness's switch: its name over its note (and the host, when there are several), and what turning it off does.
/// Nothing while no host offers harnesses; its switch is off the table while the host is away.
struct HarnessSwitchSection: View {
    let store: SettingsStore
    let harness: String
    let name: String
    var target: SettingsHost? = nil

    var body: some View {
        if let host = target ?? store.settingsHost, host.supports(.harnesses) {
            VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                if let entry = store.hostSettings.settings(of: host)?.harnesses.first(where: { $0.id == harness }) {
                    SHListCard {
                        SettingsSwitchRow(entry.name, note: Self.note(entry, host: host, several: store.hosts.count > 1), isOn: entry.on) { on in
                            store.hostSettings.post(.harness(id: harness, on: on), on: host)
                        }
                        .disabled(entry.installed == false || !host.serves(RemoteProtocol.harnessesCapability))
                    }
                    if entry.installed == false {
                        SettingsFootnote("Install \(entry.name) on \(host.name) in Shepherd Settings before signing in.")
                    } else {
                        SettingsFootnote("Existing threads keep working when disabled.")
                    }
                } else if harness != "pi", store.hostSettings.settings(of: host) != nil {
                    // Settings read, and this host doesn't run it.
                    SettingsFootnote("\(name) isn't available on \(host.name).")
                } else if host.isConnected {
                    SettingsFootnote("Reading \(name) on \(host.name)…")
                }
                if let problem = store.hostSettings.problem {
                    SHBanner(.failed, title: problem) {
                        Button("OK") { store.hostSettings.dismissProblem() }.buttonStyle(.shTouchPill)
                    }
                }
            }
        }
    }

    /// The installed version belongs to the Mac, not to this client.
    static func note(_ entry: HostSettings.Harness, host: SettingsHost, several: Bool) -> String? {
        if ["kestrel", "muse", "claude"].contains(entry.id), entry.note.first?.isNumber == true { return "\(entry.note) on \(host.name)" }
        let parts = [entry.note, several ? host.name : ""].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: Harness accounts

/// Account rows as the host reports them (`HostProviderStatus`, a harness's own store).
enum HarnessAccounts {
    /// The subscriptions to show: every one the host signed in, and those it offers a sign-in for. A provider whose sign-in the host
    /// doesn't advertise stays off the page.
    static func subscriptions(_ providers: [HostProviderStatus]) -> [HostProviderStatus] {
        (HostInventoryPresentation.providerPage(providers).groups["Subscription"] ?? []).filter { provider in
            provider.isSignedIn || provider.auth == .expired || provider.auth == .signingIn || provider.signIn.map { $0.oauth != nil } ?? true
        }
    }

    /// The keys that are set, whether saved in the harness or read from the environment.
    static func keys(_ providers: [HostProviderStatus]) -> [HostProviderStatus] {
        HostInventoryPresentation.providerPage(providers).groups["API key"] ?? []
    }

    /// The providers Add an API key offers: those with no key yet that take one.
    static func addableKeys(_ providers: [HostProviderStatus]) -> [HostProviderStatus] {
        HostInventoryPresentation.providerPage(providers).addableKeys.filter { $0.signIn.map { $0.apiKey != nil } ?? true }
    }

    /// A subscription's line: the plan and account when signed in ("ChatGPT Plus · sam.rivera@example.com").
    static func subscriptionLine(_ provider: HostProviderStatus) -> String {
        switch provider.auth {
        case .signedIn: HostInventoryPresentation.subscriptionUsage(provider) ?? provider.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Signed in"
        case .expired: "Expired · sign in again"
        case .signingIn: "Signing in…"
        default: "Not signed in"
        }
    }

    /// A key's line: "Key saved in Kestrel", or the variable the host reads it from ("From DEEPSEEK_API_KEY").
    static func keyLine(_ provider: HostProviderStatus, harnessName: String) -> String {
        switch provider.auth {
        case .environment:
            let name = provider.detail?.trimmingCharacters(in: CharacterSet(charactersIn: "$ "))
            return name.flatMap { $0.isEmpty ? nil : "From \($0)" } ?? "From the host’s environment"
        default: return "Key saved in \(harnessName)"
        }
    }

    /// A subscription's action: "Sign out" while signed in, else the sign-in, which for OpenAI is ChatGPT's.
    static func subscriptionAction(_ provider: HostProviderStatus) -> String {
        if provider.auth == .signedIn { return "Sign out" }
        if provider.auth == .expired { return "Sign in again" }
        return provider.id == "openai" ? "Sign in with ChatGPT" : "Sign in"
    }
}

/// Subscriptions and API keys: each subscription signs in or out on the host (its page opens here, then its code or
/// address goes back); keys show only once set, with Add an API key for the rest.
private struct HarnessAccountSections: View {
    let store: SettingsStore
    let target: SettingsHost?
    let engine: AgentEngine
    private var harnessName: String { HarnessModelPicker.name(of: engine) }
    private var page: ClientHostConfig.Page { .accounts(for: engine) }
    @State private var keyFor: String?
    @State private var key = ""

    var body: some View {
        let config = store.hostConfig
        HostConfigBody(store: store, target: target, configPage: page, explanation: nil) { host in
            if !host.serves(RemoteProtocol.harnessAccountsCapability) {
                SettingsFootnote("Update Shepherd on \(host.name) to sign in to \(harnessName).")
            } else if let providers = config.accounts(on: host, page: page) {
                accounts(providers, config: config, host: host)
            } else {
                SettingsFootnote("Reading \(harnessName)’s sign-ins on \(host.name)…")
            }
        }
    }

    @ViewBuilder
    private func accounts(_ providers: [HostProviderStatus], config: ClientHostConfig, host: SettingsHost) -> some View {
        let editable = config.canEdit(host)
        let busy = config.busy.contains(host.id)
        let subscriptions = HarnessAccounts.subscriptions(providers)
        let keys = HarnessAccounts.keys(providers)
        let addable = HarnessAccounts.addableKeys(providers)
        HostSignInPanel(config: config, host: host, page: page,
                        codePrompt: "After signing in, paste the code (or the whole address) the page shows.")
        if !subscriptions.isEmpty {
            SettingsSection("Subscriptions") {
                SHListCard {
                    ForEach(subscriptions) { provider in
                        let signedIn = provider.auth == .signedIn
                        HStack(spacing: SH.Space.s) {
                            SettingsRow(provider.name, subtitle: provider.problem ?? HarnessAccounts.subscriptionLine(provider), subtitleMono: false,
                                        subtitleTone: provider.problem != nil ? .failed : provider.auth == .expired ? .attention : nil,
                                        chevron: false, wrapsText: true)
                            if editable {
                                Button(HarnessAccounts.subscriptionAction(provider)) {
                                    let action: HarnessAccountAction = signedIn ? .signOut : .signIn
                                    Task { await config.perform(.harnessAccount(harness: engine.rawValue, provider: provider.id, action: action), on: host) }
                                }
                                .buttonStyle(.settingsLink)
                                .fixedSize()
                                .disabled(busy)
                                .accessibilityLabel(signedIn ? "Sign out of \(provider.name)" : "\(HarnessAccounts.subscriptionAction(provider)) with \(provider.name)")
                                .padding(.trailing, SH.Space.l)
                            }
                        }
                    }
                }
            }
        }
        if !keys.isEmpty || (editable && !addable.isEmpty) {
            SettingsSection("API keys") {
                SHListCard {
                    ForEach(keys) { provider in
                        HStack(spacing: SH.Space.s) {
                            SettingsRow(provider.name, subtitle: provider.problem ?? HarnessAccounts.keyLine(provider, harnessName: harnessName), subtitleMono: false,
                                        subtitleTone: provider.problem != nil ? .failed : nil,
                                        trailing: provider.auth == .environment ? .value("Environment") : .none, chevron: false)
                            if editable, provider.auth == .apiKey {
                                Button("Remove") {
                                    Task { await config.perform(.harnessAccount(harness: engine.rawValue, provider: provider.id, action: .signOut), on: host) }
                                }
                                .buttonStyle(.settingsLink)
                                .fixedSize()
                                .disabled(busy)
                                .accessibilityLabel("Remove \(provider.name) key")
                                .padding(.trailing, SH.Space.l)
                            }
                        }
                    }
                    if editable, !addable.isEmpty {
                        Menu {
                            ForEach(addable) { provider in
                                Button(provider.name) { key = ""; keyFor = provider.id }
                            }
                        } label: {
                            SettingsRow("Add an API key")
                        }
                        .buttonStyle(.shRow(radius: 0))
                        .disabled(busy)
                    }
                }
            }
        }
        if let provider = keyFor, let name = (addable + keys).first(where: { $0.id == provider })?.name {
            keyForm(provider: provider, name: name, config: config, host: host)
        }
        if subscriptions.isEmpty, keys.isEmpty, addable.isEmpty {
            SettingsFootnote("\(host.name) has no \(harnessName) sign-ins to show yet.")
        }
    }

    /// One key, in a secure field. It goes to the host in one request and is not kept here.
    private func keyForm(provider: String, name: String, config: ClientHostConfig, host: SettingsHost) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Text("API key for \(name)")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(Color.sh.textPrimary)
            SecureField("Key, or $VARIABLE set on the host", text: $key)
                .privacySensitive()
                .textFieldStyle(SHTextFieldStyle(mono: true))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityLabel("API key for \(name)")
            HStack(spacing: SH.Space.l) {
                Button("Save") {
                    let value = key
                    key = ""
                    Task {
                        if await config.perform(.harnessAccount(harness: engine.rawValue, provider: provider, action: .saveKey(value)), on: host) != nil {
                            keyFor = nil
                        }
                    }
                }
                .buttonStyle(.shTouchPill(.primary))
                .disabled(key.isEmpty || config.busy.contains(host.id))
                Button("Cancel") { key = ""; keyFor = nil }.buttonStyle(.shTouchPill)
            }
            SettingsFootnote("The host saves it for \(harnessName) only. Pi’s keys are separate.")
        }
        .padding(SH.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard(radius: SHListMetrics.cardRadius)
    }
}
