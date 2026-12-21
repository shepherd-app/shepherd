import SwiftUI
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
            SettingsGroup(title: "", footnote: "Turning it off hides its models. Threads already on it keep working.") {
                SettingsRow(title: row.name, subtitle: [version, "Included with Shepherd"].compactMap { $0 }.joined(separator: " · ")) {
                    SettingsSwitch(label: row.name, isOn: Binding(get: { row.on }, set: { settings.harnesses[id] = $0 }))
                }
            }
        }
    }
}

/// Only the host owns the login and key store. The Mac goes through the same requests as a paired phone.
struct KestrelSettings: View {
    let vm: ShepherdViewModel
    var preview: [HostProviderStatus]? = nil
    @State private var config = ClientHostConfig()
    @State private var selected: HostProviderStatus?

    private var host: SettingsHost? {
        if let id = vm.kestrelSettingsHostID {
            guard let remote = vm.remoteHosts.connections.first(where: { $0.id == id }) else { return nil }
            return SettingsHost(id: id, name: remote.config.name, client: remote.settingsClient, capabilities: remote.capabilities)
        }
        guard let local = vm.localHost else { return nil }
        return SettingsHost(id: local.id, name: "This Mac", client: local.settingsClient, capabilities: local.capabilities)
    }

    var body: some View {
        let target = host
        let remote = vm.kestrelSettingsHostID != nil
        SettingsPage(title: remote ? "Kestrel on \(target?.name ?? "another Mac")" : "Kestrel") {
            if !remote {
                HarnessSwitchGroup(settings: vm.settings, id: "kestrel", version: KestrelEngine.version)
            }
            if let preview {
                accounts(preview, on: nil)
            } else if let target, target.isConnected {
                if !target.supports(.harnessAccounts) {
                    SHInlineProblem(remote ? "Update Shepherd on \(target.name) to manage Kestrel accounts." : "Restart Shepherd’s background service to manage Kestrel accounts.")
                } else {
                    if let problem = config.problems[target.id], selected == nil { SHInlineProblem(problem) }
                    if let rows = config.kestrel[target.id] {
                        accounts(rows, on: target)
                            .disabled(config.busy.contains(target.id))
                    } else if config.problems[target.id] == nil {
                        Text("Reading Kestrel accounts…").font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
                    } else {
                        Button("Try again") { Task { await config.refresh(.kestrel, on: target) } }
                    }
                }
            } else {
                SHInlineProblem(remote ? "Reconnect to that Mac to manage its Kestrel accounts." : "Waiting for Shepherd’s background service…")
            }
            if !remote, let row = vm.settings.harnessRows.first(where: { $0.id == "kestrel" }), let footnote = HarnessSupport.pageFootnote(harness: row) {
                SettingsNote(text: footnote).padding(.horizontal, SH.Space.xs)
            }
        }
        // Again whenever the host says Kestrel's accounts changed, wherever that happened (another Mac's or a phone's sign-in, a
        // sheet with its own config): the page follows without being left, as Settings ▸ Pi follows its store.
        .task(id: Load(serves: target?.serves(RemoteProtocol.harnessAccountsCapability), revision: vm.harnessAccountsRevision)) {
            guard preview == nil, let target else { return }
            await config.refresh(.kestrel, on: target)
        }
        .sheet(item: $selected) { provider in
            if let target {
                KestrelLoginSheet(host: target, config: config, provider: provider, remoteName: remote ? target.name : nil)
            }
        }
    }

    private struct Load: Equatable {
        var serves: Bool?
        var revision: Int
    }

    @ViewBuilder private func accounts(_ rows: [HostProviderStatus], on host: SettingsHost?) -> some View {
        let subscriptions = rows.filter { $0.badge == "Subscription" }
        let keys = rows.filter { $0.badge == "API key" }
        SettingsGroup(title: "Subscriptions", trailing: "~/…/Kestrel") {
            ForEach(subscriptions) { row in
                SettingsRow(title: row.name, subtitle: row.detail ?? (row.isSignedIn ? "Signed in" : "Not signed in"), problem: row.problem) {
                    if row.isSignedIn {
                        remove(row, on: host)
                    } else {
                        Button(row.id == "openai" ? "Sign in with ChatGPT" : "Sign in") { selected = row }
                            .buttonStyle(.sh(.bold, size: .s))
                            .accessibilityHint("Sign in to \(row.name) for Kestrel")
                    }
                }
            }
        }
        SettingsGroup(title: "API keys") {
            ForEach(keys.filter(\.isSignedIn)) { row in
                SettingsRow(title: row.name, subtitle: row.auth == .environment ? row.detail.map { "From " + $0 } : row.detail) {
                    if row.auth == .environment {
                        Text("Environment").foregroundStyle(Color.sh.textSecondary)
                    } else {
                        remove(row, on: host)
                    }
                }
            }
            AddKeyRow(providers: keys.filter { !$0.isSignedIn }.map(\.id), names: Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0.name) })) { id in
                selected = keys.first { $0.id == id }
            }
        }
    }

    private func remove(_ row: HostProviderStatus, on host: SettingsHost?) -> some View {
        Button(row.badge == "Subscription" ? "Sign out" : "Remove") {
            guard let host else { return }
            Task { await config.perform(.harnessAccount(harness: "kestrel", provider: row.id, action: .signOut), on: host) }
        }
        .buttonStyle(.sh(.secondary, size: .s))
        .accessibilityHint("Remove \(row.name) from Kestrel")
    }
}

struct KestrelLoginSheet: View {
    let host: SettingsHost
    let config: ClientHostConfig
    let provider: HostProviderStatus
    var remoteName: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var input = ""
    @State private var paste = false
    @State private var attempt = 0
    @State private var saving = false

    private var key: Bool { provider.badge == "API key" }
    private var progress: HostSignInProgress? { config.signIns[host.id] }
    private var url: URL? { progress?.authorizationURL.flatMap(URL.init(string:)) }
    private var failure: String? {
        config.problems[host.id] ?? (progress?.phase == .failed ? progress?.message ?? "Try again." : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SHSheetHeader(key ? "API key for \(provider.name)" : "Sign in to \(provider.name)",
                          subtitle: remoteName.map { "For Kestrel on \($0)" } ?? (provider.id == "openai" ? "With your ChatGPT plan, for Kestrel" : "For Kestrel"),
                          leading: .badge(PiSignInCatalog.badge(provider.id)), close: { if !saving { dismiss() } })
            VStack(alignment: .leading, spacing: SHPiSignInMetrics.bodyGap) {
                if let failure { SHFailureBox(key ? "Couldn’t save key" : "Sign-in failed", detail: failure) }
                if key {
                    SecureField("API key", text: $input).privacySensitive().textFieldStyle(.sh(mono: true))
                } else if failure == nil {
                    let done = progress?.phase == .done
                    let site = url?.host ?? provider.name
                    SHSignInSteps {
                        SHSignInStepRow(url == nil ? "Open \(site) in your browser" : "Opened \(site) in your browser", state: url != nil || done ? .done : .now)
                        SHSignInStepRow("Waiting for you in the browser", note: "Approve Kestrel on \(site). This closes by itself when you’re done.",
                                        state: done ? .done : url == nil ? .pending : .now)
                        SHSignInStepRow("Save the sign-in to Kestrel", state: done ? .done : .pending)
                    }
                    if !done, progress?.wantsCode == true {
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
                if let url, progress?.phase == .waiting {
                    Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string) }
                        .buttonStyle(.sh(.ghost))
                }
            } actions: {
                if progress?.phase == .done {
                    Button("Done") { dismiss() }.buttonStyle(.sh(.primary)).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.buttonStyle(.sh(.ghost)).keyboardShortcut(.cancelAction).disabled(saving)
                    if key || paste && failure == nil {
                        Button(key ? "Save" : "Continue") { submit() }.buttonStyle(.sh(.primary)).keyboardShortcut(.defaultAction)
                            .disabled(input.isEmpty || saving)
                    } else if failure != nil {
                        Button("Try again") { attempt += 1 }.buttonStyle(.sh(.primary))
                    } else if let url {
                        Button("Open browser again") { openURL(url) }.buttonStyle(.sh(.secondary))
                    }
                }
            }
        }
        .frame(width: SHPiSignInMetrics.sheetWidth)
        .background(Color.sh.bgRaised)
        .interactiveDismissDisabled(saving)
        .onChange(of: url) { _, newURL in if let newURL, progress?.phase == .waiting { openURL(newURL) } }
        .task(id: attempt) {
            config.dismissProblem(on: host)
            guard !key else { return }
            paste = false
            input = ""
            await config.cancelSignIn(on: host)
            guard !Task.isCancelled else { return }
            await config.perform(.harnessAccount(harness: "kestrel", provider: provider.id, action: .signIn), on: host)
            if Task.isCancelled { await config.cancelSignIn(on: host); return }
            await config.follow(signInOn: host, page: .kestrel)
            if !Task.isCancelled, progress?.phase == .done { dismiss() }
        }
        .onDisappear {
            input = ""
            Task { await config.cancelSignIn(on: host) }
        }
    }

    private func submit() {
        let value = input
        input = ""
        saving = true
        Task {
            defer { saving = false }
            if key {
                if await config.perform(.harnessAccount(harness: "kestrel", provider: provider.id, action: .saveKey(value)), on: host) != nil { dismiss() }
            } else {
                await config.complete(signInOn: host, with: value)
                paste = false
            }
        }
    }
}
