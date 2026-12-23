import SwiftUI
import ShepherdUI
import ShepherdSessions
import ShepherdProtocol
import ShepherdCore
import ShepherdRemote

/// What the end of a local agent's thread says about signing in (PiAuthStates,
/// AgentNotSignedIn): not signed in.
enum ThreadAuthNotice: Equatable {
    /// pi can't start: nothing signs in for `provider` (nil when pi names none). `model` is the
    /// one it uses, short.
    case notSignedIn(provider: String?, model: String?, at: Date)

    static let rowID = "thread.authNotice"

    /// The card's title name ("Anthropic", or "a provider").
    static func providerName(_ provider: String?) -> String {
        provider.map(PiSignInCatalog.name) ?? "a provider"
    }

    /// What follows "This agent uses `model`.". A provider Shepherd's pi doesn't know at all (one
    /// an extension registers, switched off) is no sign-in's fault: pick another model.
    static func reason(provider: String?, available: Bool? = nil) -> String {
        let name = providerName(provider)
        if let provider, !(available ?? known(provider)) {
            return "Shepherd’s pi has no provider named \(provider); one of your extensions, switched off, may add it. "
                + "Use another model, or switch the extension on in Settings ▸ Pi. Your message is kept."
        }
        let why = provider == nil ? "Shepherd’s pi isn’t signed in to a provider for it" : "Shepherd’s pi isn’t signed in to \(name)"
        return "\(why), so the agent is waiting for you. Your message is kept."
    }

    /// Whether Shepherd can sign in to `provider` (pi's own, or one Shepherd's models.json configures).
    static func known(_ provider: String) -> Bool {
        PiProviders.names[provider] != nil || PiSignInCatalog.subscription(provider) != nil
    }
}

/// What the card's buttons do.
struct ThreadAuthActions {
    /// Opens Settings ▸ Pi ▸ Sign-in at the provider and starts it (nil: the page as it is).
    var signIn: (String?) -> Void
    /// Starts the agent again on another model.
    var useModel: (String) -> Void
    /// The models Shepherd's pi can use now.
    var models: () async -> [String]
    var providerKnown: (String) -> Bool = ThreadAuthNotice.known
}

/// The card itself, at the thread's end.
struct ThreadAuthNoticeView: View {
    let notice: ThreadAuthNotice
    let actions: ThreadAuthActions?
    @Environment(\.modelPickerContext) private var context
    @State private var picker = HarnessPickerState()
    @State private var presented = false

    var body: some View {
        switch notice {
        case .notSignedIn(let provider, let model, let at):
            SHAgentNotSignedInCard(provider: ThreadAuthNotice.providerName(provider), model: model,
                                   reason: ThreadAuthNotice.reason(provider: provider, available: provider.map { actions?.providerKnown($0) ?? ThreadAuthNotice.known($0) }),
                                   time: at.formatted(date: .omitted, time: .shortened), signIn: { actions?.signIn(provider) }) {
                Button("Use another model") {
                    picker.open(nil, recent: RecentModels.load().map(\.id), current: nil)
                    presented = true
                }
                .buttonStyle(.plain)
                .popover(isPresented: $presented) {
                    HarnessPicker(state: picker, thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                                  choose: { id in
                        presented = false
                        actions?.useModel(id)
                    }, chooseThinking: { _ in }, chooseSpeed: { _ in }, openSettings: {
                        presented = false
                        context?.openSettings($0, nil)
                    }, close: { presented = false }, retry: {
                        await context?.retryFailed(nil)
                        await loadModels(without: provider)
                    })
                    .task { await loadModels(without: provider) }
                }
            }
        }
    }

    private func loadModels(without provider: String?) async {
        var list: ModelListing
        if let context { list = await context.listing().forNewThreads }
        else { list = ModelListing(models: await actions?.models() ?? [], defaultModel: nil) }
        guard !Task.isCancelled else { return }
        // A missing Pi account doesn't exclude the same provider on another harness.
        if let provider { list.models.removeAll { $0.hasPrefix(provider + "/") } }
        picker.update(HarnessModelPicker(listing: list, on: context?.harnesses), current: nil)
    }
}
