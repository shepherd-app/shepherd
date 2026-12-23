import SwiftUI
import ShepherdSpeech
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// A window's content: the phone shell or the iPad split view by width, the app's state and the
/// window's own navigator in the environment, the chosen appearance, and hosts connected while
/// any window is in front (`MobileWindows`).
struct MobileRoot: View {
    let app: MobileApp
    let navigator: MobileNavigator
    let window: MobileWindowSeed
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// A window with its own navigator (`MobileWindowRoot`), or, without one, the app's
    /// `navigator` (a single-window root, as the fixture harness makes).
    init(app: MobileApp, navigator: MobileNavigator? = nil, window: MobileWindowSeed = .lone) {
        self.app = app
        self.navigator = navigator ?? app.navigator
        self.window = window
    }

    var body: some View {
        @Bindable var navigator = navigator
        let layout: MobileNavigator.Layout = sizeClass == .regular ? .pad : .phone
        // A ZStack, not a Group: a Group hands each modifier below to the shell, so the other shell taking its place
        // would take the sheet down and present it again, empty.
        ZStack {
            switch layout {
            case .phone: PhoneShell()
            case .pad: PadShell()
            }
        }
        .sheet(item: $navigator.presented) { presented in
            PresentedSheet(route: presented.route, fitted: layout == .pad && !presented.route.sizesItself)
            .mobileEnvironment(app, navigator: navigator, window: window)
            .preferredColorScheme(app.appearance.mode.colorScheme)
        }
        .modifier(StopAllWorkingDialogs(model: navigator.stopAll))
        .mobileEnvironment(app, navigator: navigator, window: window)
        .background(DesignRenderAnchor().allowsHitTesting(false).accessibilityHidden(true))
        .modifier(MobileCommandFocus(target: MobileCommandTarget(app: app, navigator: navigator)))
        .tint(Color.sh.primary)
        .preferredColorScheme(app.appearance.mode.colorScheme)
        .onChange(of: layout, initial: true) { _, layout in navigator.adopt(layout) }
        // The hinge reports every degree as it moves; the navigator changes only as it shuts or opens.
        .onHingeClosedChange { closed in
            HingeMemory.last = closed
            if navigator.hingeClosed != closed { navigator.hingeClosed = closed }
        }
        // Done's reading: opening another thread marks the one read before seen, as the Mac's sidebar does.
        .onChange(of: navigator.selectedThread, initial: true) { _, thread in
            SidebarThreads.of(app.hosts).select(thread)
            // The laptop arrangement belongs to its thread: another one, or none, ends it.
            if let arranged = navigator.sidePane.arranged, arranged != thread { navigator.sidePane.arranged = nil }
        }
        // A Mac that turned Orchestrators off, or was forgotten, takes its chat, Work and record off the stack, whichever is in front:
        // here, since a screen covered by them hears of nothing until it shows again.
        .onChange(of: Set(app.orchestrators.sessions.keys), initial: true) { _, serving in navigator.closeOrchestrators(except: serving) }
        .onAppear {
            self.navigator.closedOrchestratorRecord = { [orchestrators = app.orchestrators] host in
                orchestrators.session(host)?.client.inspect(nil)
            }
            self.navigator.closedSideChat = { [hosts = app.hosts, weak owner = self.navigator] thread in
                guard let owner else { return }
                SideChats.end(thread, hosts: hosts, navigator: owner)
            }
            app.windows.register(window, navigator: navigator)
            app.pushRouter.drainPending(hosts: app.hosts, windows: app.windows)
        }
        .onDisappear { app.windows.unregister(window.id, hosts: app.hosts) }
        // A pairing link (`shepherd://fleet/join?…`, from Messages or AirDrop) opens Add a Mac with it filled in; a widget's or a
        // Live Activity's link (`shepherd://`), the window it names.
        .onOpenURL { url in
            if FleetPairingLink.isPairingURL(url) {
                app.hosts.incomingPairingLink = url.absoluteString
                navigator.open(.settings(.host(nil)))
            } else {
                GlanceBridge.open(url, navigator: navigator)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Dictation (Settings ▸ Experiments ▸ Dictation): the mic before Parakeet is here opens its page in the window in
            // front; the window listening stops as it leaves the foreground.
            if phase == .active {
                MobileDictation.shared.openSettings = { [navigator] in navigator.open(.settings(.dictation)) }
                MobileDictation.shared.driver.followLanguage()
            }
            // The first phase can arrive before onAppear: the window counts only once registered.
            app.windows.register(window, navigator: navigator)
            app.windows.setPhase(window.id, phase, hosts: app.hosts)
            // Another window going away leaves this one's dictation alone; the model goes once no window is in front.
            if phase == .background {
                let inFront = app.windows.anyInFront
                if !inFront || DictationWindowKey.belongs(MobileDictation.shared.listening, to: window.id) {
                    MobileDictation.shared.interrupt()
                }
                if !inFront { Task { await ParakeetEngine.unloadModels() } }
            }
            app.pushRouter.drainPending(hosts: app.hosts, windows: app.windows)
        }
    }
}

private extension MobileRoute {
    /// The palette sizes its own sheet.
    var sizesItself: Bool {
        switch self {
        case .search(.palette), .search(.goTo): true
        default: false
        }
    }
}

/// A presented route in its own stack. On iPad it is a form over the window as tall as what it
/// holds (iPadNewThread board), not the form's full height: a scroll view offers no height of
/// its own, so the sheet takes its content's.
/// A fold or a window's resize changes `fitted` while the sheet is up, so it only ever changes values: a branch on it
/// would rebuild the stack and lose what was typed. The one branch is on the route, which a presentation never changes.
private struct PresentedSheet: View {
    let route: MobileRoute
    let fitted: Bool
    @State private var height: CGFloat = 0

    var body: some View {
        NavigationStack {
            route.destination.mobileDestinations()
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.top } action: { _, new in
                    height = new
                }
        }
        .frame(idealHeight: fitted && height > 0 ? height : nil)
        .fittedSheet(!route.sizesItself)
    }
}

private extension View {
    @ViewBuilder
    func fittedSheet(_ fitted: Bool) -> some View {
        if fitted { presentationSizing(.form.fitted(horizontal: false, vertical: true)) } else { self }
    }
}
