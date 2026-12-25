import SwiftUI
import AuthenticationServices
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
import ShepherdRemote
import ShepherdUI

struct HarnessSwitchGroup: View {
    let settings: AppSettings
    let id: String
    let version: String?

    var body: some View {
        if let row = settings.harnessRows.first(where: { $0.id == id }) {
            SettingsGroup(title: "", footnote: "Existing threads keep working when disabled.") {
                SettingsRow(title: row.name, subtitle: version) {
                    SettingsSwitch(label: row.name, isOn: Binding(get: { row.on }, set: { settings.harnesses[id] = $0 }))
                }
            }
        }
    }
}

/// SettingsRow truncates its subtitle. Show each usage window and its reset on its own line.
struct SubscriptionSettingsRow<Actions: View>: View {
    let name: String
    let detail: String
    let problem: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        SettingsActionRow {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(name).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                if !detail.isEmpty { SettingsNote(text: detail) }
                if let problem { SHInlineProblem(problem) }
            }
        } actions: { actions() }
    }
}

/// Only the host owns the login and key store. The Mac goes through the same requests as a paired phone.
struct HarnessAccountSettings: View {
    let vm: ShepherdViewModel
    var engine: AgentEngine = .kestrel
    private var name: String { HarnessModelPicker.name(of: engine) }
    private var inventory: ClientHostConfig.Page { .accounts(for: engine) }
    private var muse: MuseAccount { MuseAccount(host: vm.harnessSettingsHostID == nil ? "this Mac" : host?.name ?? "the host") }
    @State private var signingOut: HostProviderStatus?
    var preview: [HostProviderStatus]? = nil
    private var config: ClientHostConfig { vm.harnessAccountConfig }
    @State private var selected: HostProviderStatus?
    /// Another Mac's Ask before acting, once it has said.
    @State private var remoteAsks: Bool?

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
        let manager = remote ? nil : vm.settings.harnessManager.flatMap { $0.manages(engine.rawValue) ? $0 : nil }
        let version = manager?.state(engine.rawValue).version
        let showAccounts = preview != nil || remote || version != nil || (manager == nil && ![.muse, .claude, .codex].contains(engine))
        let supported = target.map { config.canRead($0) && config.canEdit($0) && (engine == .pi || $0.supports(.harnessAccounts)) }
        SettingsPage(title: remote ? "\(name) on \(target?.name ?? "another Mac")" : name) {
            if let manager {
                HarnessInstallationCard(manager: manager, settings: vm.settings, id: engine.rawValue)
            } else if !remote, engine == .kestrel {
                HarnessSwitchGroup(settings: vm.settings, id: "kestrel", version: KestrelEngine.version)
            }
            if engine == .codex {
                VStack(alignment: .leading, spacing: SH.Space.xs) {
                    if let asks = remote ? remoteAsks : HarnessSettings.asksFirst("codex", in: vm.settings.harnessOptions) {
                        SettingsNote(text: CodexAccount.access(asks: asks))
                    }
                    SettingsNote(text: CodexAccount.home)
                }
                .padding(.horizontal, SH.Space.xs)
            }
            if showAccounts {
                accountGroups(target: target, remote: remote, supported: supported)
            }
            // Another Mac's settings are changed there, or from a phone.
            if !remote {
                HarnessOptionGroups(settings: vm.settings, harness: engine.rawValue)
            }
        }
        .task(id: remote && engine == .codex && target?.isConnected == true ? target?.id : nil) {
            remoteAsks = nil
            guard remote, engine == .codex else { return }
            remoteAsks = await target?.asksFirst("codex")
        }
        // Load after installation, and whenever the host reports an account change.
        .task(id: Load(serves: showAccounts && target?.isConnected == true ? supported : nil,
                       version: version, revision: vm.harnessAccountsRevision)) {
            guard showAccounts, preview == nil, let target, target.isConnected, supported == true else { return }
            await config.refresh(inventory, on: target)
        }
        .alert("Sign out of Muse Code?", isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }), presenting: signingOut) { row in
            Button("Sign out", role: .destructive) { if let target { signOut(row, on: target) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(muse.warning) }
        .sheet(item: $selected) { provider in
            if let target {
                HarnessLoginSheet(host: target, config: config, provider: provider, engine: engine, remoteName: remote ? target.name : nil)
            }
        }
    }

    @ViewBuilder private func accountGroups(target: SettingsHost?, remote: Bool, supported: Bool?) -> some View {
        Group {
            if let preview {
                accounts(preview, on: nil)
            } else if let target, target.isConnected {
                if supported != true {
                    SHInlineProblem(remote ? "Update Shepherd on \(target.name) to manage \(name) accounts." : "Restart Shepherd’s background service to manage \(name) accounts.")
                } else {
                    if let problem = config.problems[target.id], selected == nil { SHInlineProblem(problem) }
                    if let rows = config.accounts(on: target, page: inventory) {
                        accounts(rows, on: target)
                            .disabled(config.busy.contains(target.id))
                    } else if config.problems[target.id] == nil {
                        Text("Reading \(name) accounts…").font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary).shOnLongWait()
                    } else {
                        Button("Try again") { Task { await config.refresh(inventory, on: target) } }
                    }
                }
            } else {
                let problem = remote ? "Reconnect to that Mac to manage its \(name) accounts." : "Waiting for Shepherd’s background service…"
                SHInlineProblem(problem).accessibilityLabel(Text(problem))
                // What that Mac listed before stays, with nothing to change it by, while it reconnects.
                if let target, let rows = config.accounts(on: target, page: inventory) { accounts(rows, on: target).disabled(true) }
            }
            if !remote, let row = vm.settings.harnessRows.first(where: { $0.id == engine.rawValue }), let footnote = HarnessSupport.gapSentence(harness: row) {
                SettingsNote(text: footnote).padding(.horizontal, SH.Space.xs)
            }
        }
    }

    private struct Load: Equatable {
        var serves: Bool?
        var version: String?
        var revision: Int
    }

    /// Codex keeps one login, so each row says what signing in to it would replace.
    @ViewBuilder private func codexAccounts(_ rows: [HostProviderStatus], on host: SettingsHost?) -> some View {
        SettingsGroup(title: "Subscription") {
            ForEach(rows.filter { $0.badge == "Subscription" }) { row in
                codexRow(row, among: rows, detail: CodexAccount.subscription(row), action: "Sign in with ChatGPT", on: host)
            }
        }
        SettingsGroup(title: "API keys") {
            ForEach(rows.filter { $0.badge == "API key" }) { row in
                codexRow(row, among: rows, detail: CodexAccount.key(row), action: "Add API key", on: host)
            }
        }
        if let host, rows.contains(where: { $0.problem != nil }) {
            Button("Check again") {
                let local = vm.harnessSettingsHostID == nil
                Task {
                    await config.refresh(.codex, on: host)
                    // This app keeps its own look at codex, which its switch and pickers follow.
                    if local { await vm.settings.look(at: CodexDiscovery.shared, force: true) }
                }
            }
            .buttonStyle(.sh(.secondary, size: .s))
        }
    }

    private func codexRow(_ row: HostProviderStatus, among rows: [HostProviderStatus], detail: String, action: String,
                          on host: SettingsHost?) -> some View {
        SubscriptionSettingsRow(name: row.name,
                                detail: [detail, CodexAccount.replaces(row, among: rows)].compactMap { $0 }.joined(separator: "\n"),
                                problem: row.problem) {
            if row.isSignedIn {
                remove(row, on: host)
            } else {
                Button(action) { selected = row }
                    .buttonStyle(.sh(.bold, size: .s))
                    .accessibilityHint("Sign in to \(row.name) for \(name)")
            }
        }
    }

    @ViewBuilder private func accounts(_ rows: [HostProviderStatus], on host: SettingsHost?) -> some View {
        if engine == .codex {
            codexAccounts(rows, on: host)
        } else {
            otherAccounts(rows, on: host)
        }
    }

    @ViewBuilder private func otherAccounts(_ rows: [HostProviderStatus], on host: SettingsHost?) -> some View {
        let subscriptions = rows.filter { $0.badge == "Subscription" }
        let keys = rows.filter { $0.badge == "API key" }
        let isMuse = engine == .muse
        let footnote = subscriptions.first?.isSignedIn == true ? muse.warning : muse.sharing
        SettingsGroup(title: isMuse ? "Subscription" : "Subscriptions", footnote: isMuse ? footnote : nil,
                      trailing: engine == .kestrel && vm.harnessSettingsHostID == nil ? "~/…/Kestrel" : nil) {
            ForEach(subscriptions) { row in
                let detail = isMuse ? muse.subscription(row) : (row.isSignedIn ? HostInventoryPresentation.subscriptionUsage(row) ?? row.detail ?? "Signed in" : row.detail ?? "Not signed in")
                SubscriptionSettingsRow(name: isMuse ? "Meta" : row.name, detail: detail, problem: row.problem) {
                    if row.isSignedIn {
                        remove(row, on: host)
                    } else {
                        Button(isMuse ? "Sign in with Meta" : engine == .kestrel && row.id == "openai" ? "Sign in with ChatGPT" : "Sign in") { selected = row }
                            .buttonStyle(.sh(.bold, size: .s))
                            .disabled(engine == .pi && row.signIn.map { $0.oauth == nil } == true)
                            .accessibilityHint("Sign in to \(row.name) for \(name)")
                    }
                }
            }
        }
        SettingsGroup(title: "API keys") {
            ForEach(keys.filter { isMuse || $0.isSignedIn }) { row in
                SettingsRow(title: isMuse ? "Meta" : row.name, subtitle: isMuse ? MuseAccount.key(row) : row.auth == .environment ? row.detail.map { "From " + $0 } : row.detail, problem: row.problem) {
                    if !row.isSignedIn {
                        Button("Add API key") { selected = row }.buttonStyle(.sh(.bold, size: .s))
                    } else if row.auth == .environment {
                        Text("Environment").foregroundStyle(Color.sh.textSecondary)
                    } else {
                        remove(row, on: host)
                    }
                }
            }
            if !isMuse {
                AddKeyRow(providers: keys.filter { !$0.isSignedIn }.map(\.id), names: Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0.name) })) { id in
                    selected = keys.first { $0.id == id }
                }
            }
        }
    }

    private func remove(_ row: HostProviderStatus, on host: SettingsHost?) -> some View {
        Button(row.badge == "Subscription" ? "Sign out" : "Remove") {
            guard let host else { return }
            if engine == .muse, row.badge == "Subscription" { signingOut = row }
            else { signOut(row, on: host) }
        }
        .buttonStyle(.sh(.secondary, size: .s))
        .accessibilityHint("Remove \(row.name) from \(name)")
    }

    private func signOut(_ row: HostProviderStatus, on host: SettingsHost) {
        let request: RemoteHostConfigRequest = engine == .pi ? .providerSignOut(provider: row.id)
            : .harnessAccount(harness: engine.rawValue, provider: row.id, action: .signOut)
        Task { await config.perform(request, on: host) }
    }
}

struct HarnessLoginSheet: View {
    let host: SettingsHost
    let config: ClientHostConfig
    let provider: HostProviderStatus
    var engine: AgentEngine = .kestrel
    var remoteName: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var input = ""
    @State private var paste = false
    @State private var attempt = 0
    /// The sign-in this sheet started, once the host answers.
    @State private var signIn: UUID?
    @State private var verification: MuseVerification?
    @State private var browserProblem: String?
    /// Codex and Antigravity: the person chose a code over this Mac's browser.
    @State private var useCode = false

    @MainActor private final class MuseVerification: NSObject, ASWebAuthenticationPresentationContextProviding {
        let window: NSWindow
        let session: ASWebAuthenticationSession

        init(url: URL, window: NSWindow) {
            self.window = window
            // Device-code verification has no callback. The host reports completion via polling.
            session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, _ in }
            super.init()
            session.presentationContextProvider = self
        }

        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
    }

    private func openSignIn(_ url: URL) {
        guard engine == .muse else { openURL(url); return }
        verification?.session.cancel()
        browserProblem = "Couldn’t open Meta sign-in. Try again."
        guard let window = MainWindow.window else { return }
        let browser = MuseVerification(url: url, window: window.attachedSheet ?? window)
        verification = browser
        if browser.session.start() { browserProblem = nil }
    }
    @State private var saving = false

    private struct Following: Equatable {
        var signIn: UUID?
        var connected: Bool
    }

    private var name: String { HarnessModelPicker.name(of: engine) }
    private var key: Bool { provider.badge == "API key" && (engine != .pi || provider.signIn?.keyForm != false) }
    private var page: ClientHostConfig.Page { .accounts(for: engine) }
    /// Codex's and Antigravity's browser sign-ins answer on the host's loopback, so only the Mac that runs the host takes them.
    private var hostBrowser: Bool { [.codex, .antigravity].contains(engine) && remoteName == nil && !useCode && !key }
    private var replaces: String? {
        engine == .codex ? CodexAccount.replaces(provider, among: config.accounts(on: host, page: page) ?? []) : nil
    }
    private var progress: HostSignInProgress? { key ? nil : config.progress(on: host, page: page) }
    private var url: URL? {
        // A paired host can send an address to open automatically. Never dispatch app or file URLs.
        if engine == .muse { return MuseAccount.verificationURL(progress?.authorizationURL) }
        if engine == .codex { return CodexAccount.verificationURL(progress?.authorizationURL) }
        if engine == .antigravity { return HostSignInProgress.antigravityAuthorizationURL(progress?.authorizationURL) }
        if engine == .claude, remoteName == nil, let address = progress?.localAuthorizationURL,
           let local = URL(string: address), local.scheme == "https", local.host == "claude.com",
           local.path == "/cai/oauth/authorize", local.user == nil, local.password == nil, local.port == nil {
            return local
        }
        guard let address = progress?.authorizationURL, let url = URL(string: address), url.host != nil,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }
    /// Google's code is in, and its page has nothing more to do.
    private var confirming: Bool { engine == .antigravity && progress?.phase == .waiting && progress?.prompt == nil && progress?.message != nil }
    private var failure: String? {
        if let browserProblem { return browserProblem }
        if progress?.authorizationURL != nil, url == nil { return "The host sent an invalid sign-in address." }
        return config.problems[host.id] ?? (progress?.phase == .failed ? progress?.message ?? "Try again." : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SHSheetHeader(key ? "API key for \(provider.name)" : "Sign in to \(provider.name)",
                          subtitle: remoteName.map { "For \(name) on \($0)" } ?? (engine == .kestrel && provider.id == "openai" ? "With your ChatGPT plan, for Kestrel" : "For \(name)"),
                          close: { if !saving { dismiss() } })
            VStack(alignment: .leading, spacing: SHPiSignInMetrics.bodyGap) {
                if let failure { SHFailureBox(key ? "Couldn’t save key" : "Sign-in failed", detail: failure) }
                if let replaces { SettingsNote(text: replaces) }
                if engine == .codex, !key, !hostBrowser { SettingsNote(text: CodexAccount.deviceHelp) }
                if key {
                    SecureField("API key", text: $input).privacySensitive().textFieldStyle(.sh(mono: true))
                } else if failure == nil {
                    let done = progress?.phase == .done
                    let site = url?.host ?? provider.name
                    if let deviceCode = progress?.deviceCode ?? (engine == .muse ? progress?.message : nil) {
                        Text(deviceCode).font(.sh(.mono, weight: .semibold)).textSelection(.enabled).privacySensitive()
                        Text("Enter this code on the sign-in page.")
                    }
                    if engine == .claude, progress?.prompt == nil {
                        Text(progress?.message ?? (done ? "Signed in." : url == nil ? "Starting Claude Code sign-in…" : "Approve Claude Code in your browser."))
                    } else if engine != .muse, let prompt = progress?.prompt {
                        Text(prompt.message)
                        if prompt.kind == .select {
                            Menu("Choose…") {
                                ForEach(prompt.options, id: \.id) { option in
                                    Button(option.label) { input = option.id; submit() }
                                }
                            }
                            .disabled(saving)
                        } else {
                            SecureField(prompt.placeholder ?? "Answer", text: $input)
                                .privacySensitive().textFieldStyle(.sh(mono: true)).accessibilityLabel(prompt.message)
                        }
                    } else if confirming, let message = progress?.message {
                        SHBusyLabel(message)
                    } else {
                        SHSignInSteps {
                            SHSignInStepRow(url == nil ? "Open \(site) in your browser" : "Opened \(site) in your browser", state: url != nil || done ? .done : .now)
                            SHSignInStepRow("Waiting for you in the browser", note: "Approve \(name) on \(site). This closes by itself when you’re done.",
                                            state: done ? .done : url == nil ? .pending : .now)
                            SHSignInStepRow("Save the sign-in to \(name)", state: done ? .done : .pending)
                        }
                    }
                    if engine != .muse, !done, progress?.prompt == nil, progress?.wantsCode == true {
                        if paste {
                            SecureField("Paste the callback address", text: $input).privacySensitive().textFieldStyle(.sh(mono: true))
                        } else {
                            HStack {
                                Text("Browser on another computer?").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                                Button("Paste a code instead") { paste = true }.buttonStyle(.sh(.ghost, size: .s))
                            }
                        }
                    }
                }
            }
            .padding(.top, SHPiSignInMetrics.bodyTop)
            .padding(.horizontal, SHPiSignInMetrics.sheetInset)
            .padding(.bottom, SHPiSignInMetrics.bodyBottom)
            SHSheetFooter {
                if hostBrowser, progress?.phase != .done {
                    Button("Use a code instead") { useCode = true; attempt += 1 }.buttonStyle(.sh(.ghost))
                } else if engine == .claude, let url, progress?.phase == .waiting {
                    Button("Open browser") { openSignIn(url) }.buttonStyle(.sh(.ghost))
                } else if let url, progress?.phase == .waiting, !confirming {
                    Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string) }
                        .buttonStyle(.sh(.ghost))
                }
            } actions: {
                if progress?.phase == .done {
                    Button("Done") { dismiss() }.buttonStyle(.sh(.primary)).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.buttonStyle(.sh(.ghost)).keyboardShortcut(.cancelAction).disabled(saving)
                    if key || engine != .muse && (paste || progress?.prompt.map { $0.kind != .select } == true) && failure == nil {
                        Button(key ? "Save" : "Continue") { submit() }.buttonStyle(.sh(.primary)).keyboardShortcut(.defaultAction)
                            .disabled(input.isEmpty || saving)
                    } else if failure != nil {
                        Button("Try again") { attempt += 1 }.buttonStyle(.sh(.primary))
                    } else if let url, engine != .claude, !confirming {
                        Button("Open browser again") { openSignIn(url) }.buttonStyle(.sh(.secondary))
                    }
                }
            }
        }
        .frame(width: SHPiSignInMetrics.sheetWidth)
        .background(Color.sh.bgRaised)
        .interactiveDismissDisabled(saving)
        .onChange(of: progress?.prompt?.id) { _, _ in input = "" }
        .onChange(of: url) { _, newURL in
            guard let newURL, progress?.phase == .waiting else { return }
            // agy has opened this one itself.
            if engine == .antigravity, hostBrowser { return }
            // The CLI may print its manual fallback first. Don't open two tabs or
            // send a local user down the code path before BROWSER has run.
            if engine == .claude, remoteName == nil, progress?.localAuthorizationURL == nil { return }
            openSignIn(newURL)
        }
        .task(id: attempt) {
            verification?.session.cancel()
            verification = nil
            browserProblem = nil
            signIn = nil
            config.dismissProblem(on: host)
            guard !key else { return }
            paste = false
            input = ""
            if progress != nil { await config.cancelSignIn(on: host) }
            guard !Task.isCancelled else { return }
            let request: RemoteHostConfigRequest = engine == .pi
                ? .providerSignIn(provider: provider.id, method: provider.badge == "API key" ? .apiKey : .oauth)
                : .harnessAccount(harness: engine.rawValue, provider: provider.id, action: hostBrowser ? .signInInBrowser : .signIn)
            let result = await config.perform(request, on: host)
            if Task.isCancelled {
                if progress != nil { await config.cancelSignIn(on: host) }
                return
            }
            if case .signIn(let started) = result { signIn = started.id }
        }
        // Following is apart from starting: a lost connection ends a follow, and the host's return starts another.
        .task(id: Following(signIn: signIn, connected: host.isConnected)) {
            guard let signIn, progress?.id == signIn else { return }
            await config.follow(signInOn: host, page: page)
            if !Task.isCancelled, progress?.phase == .done { dismiss() }
        }
        .onDisappear {
            verification?.session.cancel()
            verification = nil
            input = ""
            if let id = progress?.id {
                Task { if config.signIns[host.id]?.id == id { await config.cancelSignIn(on: host) } }
            }
        }
    }

    private func submit() {
        let value = input
        let question = progress
        input = ""
        saving = true
        Task {
            defer { saving = false }
            if key {
                let request: RemoteHostConfigRequest = engine == .pi ? .providerKey(provider: provider.id, key: value)
                    : .harnessAccount(harness: engine.rawValue, provider: provider.id, action: .saveKey(value))
                if await config.perform(request, on: host) != nil { dismiss() }
            } else {
                await config.complete(signInOn: host, with: value, signInID: question?.id, promptID: question?.prompt?.id)
                paste = false
            }
        }
    }
}
