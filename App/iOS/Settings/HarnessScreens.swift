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

    /// The Mac the harness list and pages show, away or not.
    var harnessHost: SettingsHost? { SettingsHost.kept(in: hosts) }

    /// Its harnesses, as last heard.
    var knownHarnesses: [HostSettings.Harness] { harnessHost.map { hostSettings.harnesses(of: $0) } ?? [] }

    var showsMuse: Bool { harnessHost?.supports(.harnesses) == true && harness("muse") != nil }

    var showsCodex: Bool { harnessHost?.supports(.harnesses) == true && harness("codex") != nil }
    var showsAntigravity: Bool { harnessHost?.supports(.harnesses) == true && harness("antigravity") != nil }

    /// The host whose settings these pages change offers harnesses: Agents and Tools keep Shepherd's own settings and pi's are on
    /// Pi. A settings host that predates `harnesses.v1` keeps the old layout, pi's settings on Agents and Tools.
    var harnessLayout: Bool { settingsHost.map { $0.supports(.harnesses) } ?? showsHarnesses }

    /// The described rows the settings host's pages draw now; every one until its settings are read.
    var catalogShown: SettingsCatalog.Shown {
        guard let host = settingsHost, let settings else { return .everything }
        return SettingsCatalog.Shown(settings, on: host)
    }

    /// The harness host's own entry for a harness, once it has ever said.
    func harness(_ id: String) -> HostSettings.Harness? { knownHarnesses.first { $0.id == id } }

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
        let target = store.harnessHost
        ScrollViewReader { proxy in
            SettingsPageScaffold(SettingsPage.pi.title, store: store) {
                HarnessSwitchSection(store: store, harness: "pi", name: "Pi", target: target)
                // While its Mac is away the rest of the page would be another Mac's: only what that Mac last listed shows.
                if let target, target.id != store.settingsHost?.id {
                    ProviderSections(store: store, target: target)
                } else {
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
                        HostSettingsSections(store: store, groups: [.context, .subagents], harness: "pi")
                    } else if store.showsHarnesses {
                        // A settings host that predates harnesses keeps pi's extensions and switches on Tools and Agents.
                        ProviderSections(store: store)
                    }
                }
            }
        }
    }
}

/// A harness's switch, then its subscriptions and API keys. Codex's page can name its own Mac, as a picker does, and says
/// how its threads run and where its sign-in is kept.
struct HarnessAccountScreen: View {
    let engine: AgentEngine
    var hostID: UUID? = nil
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let store = SettingsStore.of(hosts)
        let name = HarnessModelPicker.name(of: engine)
        // As on MuseScreen: a sign-in keeps the page on its Mac while the browser has the phone. A named Mac that went away
        // is never swapped for another.
        let target: SettingsHost? = if let hostID { store.hosts.first { $0.id == hostID } }
            else { store.hostConfig.signingHost(in: store.hosts, page: .accounts(for: engine)) ?? store.harnessHost }
        let entry = target.flatMap { store.hostSettings.harnesses(of: $0).first { $0.id == engine.rawValue } }
        SettingsPageScaffold(name, store: store) {
            if let target {
                HarnessSwitchSection(store: store, harness: engine.rawValue, name: name, target: target)
                if engine == .codex {
                    VStack(alignment: .leading, spacing: SH.Space.xs) {
                        if let asks = store.asksFirst("codex", on: target) { SettingsFootnote(CodexAccount.access(asks: asks)) }
                        SettingsFootnote(CodexAccount.home)
                    }
                }
                if let entry, entry.installed != false {
                    HarnessAccountSections(store: store, engine: engine, target: target).id(target.id)
                    if let footnote = HarnessSupport.gapSentence(harness: entry) { SettingsFootnote(footnote) }
                } else if engine == .codex, let entry {
                    SettingsFootnote(CodexAccount.unavailable(note: entry.note, host: target.name)).shOnLongWait(entry.note == "Checking")
                    if entry.note != CodexAccount.notInstalled {
                        Button("Check again") { Task { await store.refresh() } }.buttonStyle(.shTouchPill).disabled(!target.isConnected)
                    }
                }
                HarnessOptionSections(store: store, harness: engine.rawValue, host: target)
            } else {
                SettingsFootnote(hostID == nil ? "Add a host in Settings ▸ Fleet to see this." : "Reconnect to the Mac that runs \(name).")
            }
        }
        // The Mac looks for codex after it answers, then says what it found: whether it is there, and which version.
        .task(id: target.flatMap { store.mobileHost($0.id)?.modelCatalogID }) {
            if engine == .codex, let target { await store.hostSettings.refresh(target) }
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
                if let entry = store.hostSettings.harnesses(of: host).first(where: { $0.id == harness }) {
                    SHListCard {
                        SettingsSwitchRow(entry.name, note: Self.note(entry, host: host, several: store.hosts.count > 1), isOn: entry.on) { on in
                            store.hostSettings.post(.harness(id: harness, on: on), on: host)
                        }
                        // A change needs the Mac's settings read, not only remembered.
                        .disabled(entry.installed == false || !host.serves(RemoteProtocol.harnessesCapability)
                                  || store.hostSettings.settings(of: host) == nil)
                    }
                    if entry.installed != false {
                        SettingsFootnote("Existing threads keep working when disabled.")
                    } else if harness != AgentEngine.codex.rawValue {
                        // Codex's page says what its Mac needs in its own words.
                        SettingsFootnote("Install \(entry.name) on \(host.name) in Shepherd Settings before signing in.")
                    }
                } else if harness != "pi", store.hostSettings.settings(of: host) != nil {
                    // Settings read, and this host doesn't run it.
                    SettingsFootnote("\(name) isn't available on \(host.name).")
                } else if host.isConnected {
                    SettingsFootnote("Reading \(name) on \(host.name)…").shOnLongWait()
                } else if harness != "pi" {
                    SettingsFootnote("\(host.name) is offline.")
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
        if ["kestrel", "muse", "claude", "codex"].contains(entry.id), entry.note.first?.isNumber == true { return "\(entry.note) on \(host.name)" }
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

    /// A key's line: "Key saved in Kestrel", or the variable the host reads it from ("From DEEPSEEK_API_KEY").
    static func keyLine(_ provider: HostProviderStatus, harnessName: String) -> String {
        switch provider.auth {
        case .checkFailed: return HostInventoryPresentation.authWord(provider.auth)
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

    /// What VoiceOver reads for it, which names the provider once.
    static func subscriptionActionLabel(_ provider: HostProviderStatus) -> String {
        let action = subscriptionAction(provider)
        if provider.auth == .signedIn { return "\(action) of \(provider.name)" }
        return action.contains(" with ") ? action : "\(action) with \(provider.name)"
    }
}

/// A harness's subscriptions and API keys: each subscription signs in or out on the host (its page opens here, then its code or
/// address goes back); keys show only once set, with Add an API key for the rest.
private struct HarnessAccountSections: View {
    let store: SettingsStore
    let engine: AgentEngine
    let target: SettingsHost
    private var harnessName: String { HarnessModelPicker.name(of: engine) }
    private var page: ClientHostConfig.Page { .accounts(for: engine) }
    @State private var keyFor: String?
    @State private var key = ""

    var body: some View {
        let config = store.hostConfig
        HostConfigBody(store: store, target: target, configPage: page, explanation: nil) { host in
            if !host.supports(.harnessAccounts) {
                SettingsFootnote("Update Shepherd on \(host.name) to sign in to \(harnessName).")
            } else if let providers = config.accounts(on: host, page: page) {
                accounts(providers, config: config, host: host)
            } else {
                SettingsFootnote("Reading \(harnessName)’s sign-ins on \(host.name)…").shOnLongWait()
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
                            SettingsRow(provider.name, subtitle: provider.problem ?? line(HostInventoryPresentation.subscriptionLine(provider), provider, among: providers),
                                        subtitleMono: false,
                                        subtitleTone: provider.problem != nil ? .failed : provider.auth == .expired ? .attention : nil,
                                        chevron: false, wrapsText: true)
                            if provider.auth == .checkFailed {
                                retry(config, on: host)
                            } else if editable {
                                Button(HarnessAccounts.subscriptionAction(provider)) {
                                    let action: HarnessAccountAction = signedIn ? .signOut : .signIn
                                    Task { await config.perform(.harnessAccount(harness: engine.rawValue, provider: provider.id, action: action), on: host) }
                                }
                                .buttonStyle(.settingsLink)
                                .fixedSize()
                                .disabled(busy)
                                .accessibilityLabel(HarnessAccounts.subscriptionActionLabel(provider))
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
                            SettingsRow(provider.name, subtitle: provider.problem ?? HarnessAccounts.keyLine(provider, harnessName: harnessName),
                                        subtitleMono: false,
                                        subtitleTone: provider.problem != nil ? .failed : nil,
                                        trailing: provider.auth == .environment ? .value("Environment") : .none, chevron: false)
                            if provider.auth == .checkFailed {
                                retry(config, on: host)
                            } else if editable, provider.auth == .apiKey {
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
                            SettingsRow("Add an API key", subtitle: addable.lazy.compactMap { replaces($0, among: providers) }.first,
                                        subtitleMono: false, wrapsText: true)
                        }
                        .buttonStyle(.shRow(radius: 0))
                        .disabled(busy)
                    }
                }
            }
        }
        if editable, let provider = keyFor, let name = (addable + keys).first(where: { $0.id == provider && $0.auth != .checkFailed })?.name {
            keyForm(provider: provider, name: name, config: config, host: host)
        }
        if subscriptions.isEmpty, keys.isEmpty, addable.isEmpty {
            SettingsFootnote("\(host.name) has no \(harnessName) sign-ins to show yet.")
        }
    }

    private func retry(_ config: ClientHostConfig, on host: SettingsHost) -> some View {
        Button("Try again") { Task { await config.refresh(page, on: host) } }
            .buttonStyle(.settingsLink)
            .fixedSize()
            .disabled(config.busy.contains(host.id))
            .padding(.trailing, SH.Space.l)
    }

    private func replaces(_ provider: HostProviderStatus, among providers: [HostProviderStatus]) -> String? {
        engine == .codex ? CodexAccount.replaces(provider, among: providers) : nil
    }

    private func line(_ text: String, _ provider: HostProviderStatus, among providers: [HostProviderStatus]) -> String {
        [text, replaces(provider, among: providers)].compactMap { $0 }.joined(separator: "\n")
    }

    /// One key, in a secure field. It goes to the host in one request and is not kept here.
    private func keyForm(provider: String, name: String, config: ClientHostConfig, host: SettingsHost) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Text("API key for \(name)")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(Color.sh.textPrimary)
            SecureField(engine == .codex ? "OpenAI API key" : "Key, or $VARIABLE set on the host", text: $key)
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
