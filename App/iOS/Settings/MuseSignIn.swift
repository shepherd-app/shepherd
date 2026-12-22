import AuthenticationServices
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// The Mac polls Meta. The phone or iPad only displays the verification page,
/// after the person has had a chance to read or copy the device code.
struct MuseSignIn: View {
    let config: ClientHostConfig
    let host: SettingsHost
    @State private var browser = MuseVerificationBrowser()
    @State private var problem: String?

    var body: some View {
        if let progress = config.progress(on: host, page: .muse) {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                switch progress.phase {
                case .starting:
                    SHBusyLabel("Starting…")
                case .waiting:
                    if let url = MuseAccount.verificationURL(progress.authorizationURL) {
                        if let code = progress.deviceCode ?? progress.message {
                            Text(code).font(.sh(.mono, weight: .semibold)).textSelection(.enabled).privacySensitive()
                            SettingsFootnote("Enter this code on the Meta sign-in page.")
                        }
                        if let problem { SettingsFootnote(problem, tone: .failed) }
                        Button("Open Meta sign-in") {
                            problem = browser.open(url) ? nil : "Couldn’t open the sign-in page. Try again."
                        }
                        .buttonStyle(.shTouchPill(.primary))
                    } else {
                        SettingsFootnote("The host sent an invalid Meta sign-in address.", tone: .failed)
                    }
                case .failed:
                    SettingsFootnote(progress.message ?? "Sign-in failed. Try again.", tone: .failed)
                case .done: EmptyView()
                }
                if progress.phase == .starting || progress.phase == .waiting {
                    Button("Cancel") { Task { await cancel(progress.id) } }.buttonStyle(.settingsLink)
                }
            }
            .background { MuseBrowserAnchor(browser: browser).allowsHitTesting(false) }
            .task(id: progress.id) {
                problem = nil
                await config.follow(signInOn: host, page: .muse)
            }
            .onChange(of: progress.phase) { _, phase in
                if phase != .waiting { browser.close() }
            }
            .onDisappear {
                browser.close()
                Task { await cancel(progress.id) }
            }
        }
    }

    private func cancel(_ id: UUID) async {
        guard config.progress(on: host, page: .muse)?.id == id else { return }
        await config.cancelSignIn(on: host)
    }
}

/// Anchor the sheet to the scene displaying the account, including Duo and iPad.
@MainActor
private final class MuseVerificationBrowser: UIView {
    private var session: ASWebAuthenticationSession?
    private var context: Context?

    func open(_ url: URL) -> Bool {
        guard let window else { return false }
        close()
        let anchor = Context(window: window)
        // Device authorization has no callback URL. Polling dismisses the sheet;
        // closing it manually lets the person check the code and reopen the page.
        let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, _ in }
        auth.presentationContextProvider = anchor
        context = anchor
        session = auth
        guard auth.start() else { close(); return false }
        return true
    }

    func close() {
        session?.cancel()
        session = nil
        context = nil
    }

    @MainActor private final class Context: NSObject, ASWebAuthenticationPresentationContextProviding {
        let window: UIWindow
        init(window: UIWindow) { self.window = window }
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
    }
}

private struct MuseBrowserAnchor: UIViewRepresentable {
    let browser: MuseVerificationBrowser
    func makeUIView(context: Context) -> MuseVerificationBrowser { browser }
    func updateUIView(_ view: MuseVerificationBrowser, context: Context) {}
}
