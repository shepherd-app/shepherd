import SwiftUI
import UIKit
import ShepherdRemote
import ShepherdUI

// The screenshot harness's app: the shipped app's views and stores, fed by in-process fixture
// hosts over real TCP (`FixtureHost`). run-simulator.sh compiles it from App/iOS (all but
// App/ShepherdIOSApp.swift) and the fixtures; it is never part of the shipped app, and it never
// touches the Keychain or the user's preferences.
//
// Environment (passed by run-simulator.sh as SIMCTL_CHILD_*):
//   FIXTURE_SCREEN       a name from FixtureCatalog (default "home")
//   FIXTURE_SCHEME       light or dark (default dark)
//   FIXTURE_ORIENTATION  portrait (default) or landscape
//   FIXTURE_SIDEBAR      "shown" opens the iPad sidebar over a portrait thread
//   FIXTURE_FRAME_WIDTH  the app's window width in points, as Split View and Slide Over give it (compact below 600)
//   FIXTURE_FRAME_EDGE   leading or trailing: the side of the scene that window takes (default: centred)
//   FIXTURE_AUTOPILOT    pane:<count>:<interval>:<first delay>: the app toggles its thread's side pane itself (UI flows), logging to FIXTURE_AUTOPILOT_LOG;
//                        attach:<count>:<interval>:<first delay> attaches an image to the open thread's composer, as the picker's result does
//   FIXTURE_AUTOPILOT    width:<count>:<interval>:<first delay> with FIXTURE_AUTOPILOT_WIDTHS: the framed window (FIXTURE_FRAME_WIDTH) takes each width in turn
//   FIXTURE_COLD_PICTURES "1": the board pictures kept on disk are removed first (UI flows)
//   FIXTURE_RESTORED     "1": the screen's routes are open before the first frame, as a restored window has them (`MobileWindowRoot.start`),
//                        not opened once the hosts have answered, and each Mac's state is what it last said (UI flows: a relaunch)
//   FIXTURE_SECTION_ORDER the sidebar's saved section order, comma separated (SidebarSectionOrder), or "keep": the last launch's
//   FIXTURE_HINGE_MEMORY "forget": the app starts as on a first launch, not knowing the hinge (UI flows; Support/Fold.swift)
// A screen may open more windows (`FixtureWindows.open`); windows left from an earlier run close.
// It prints "FIXTURE READY <screen>" once the screen has settled, and
// "FIXTURE REQUESTS <host> <kinds>" for every host.

@main
struct ThreadSimulatorFixture: App {
    @State private var runner = FixtureRunner()

    init() {
        SHRenderProbe.disabledScrollAnchor = ProcessInfo.processInfo.environment["FIXTURE_SCROLL_ANCHOR_OFF"]
    }

    var body: some Scene {
        // Windows as the shipped app has them: a window a screen opens (`FixtureWindows.open`) is
        // a `MobileWindowRoot`; any other (the launch window, or one the system restored from an
        // earlier run, which `closeOthers` then closes) runs the fixture with the app's navigator.
        WindowGroup(for: MobileWindowSeed.self) { $seed in
            if let app = runner.app {
                if !FixtureWindows.shared.opened.contains(seed.id) {
                    FixturePrimaryWindow(app: app)
                        .background(FixtureSceneProbe { scene in
                            if FixtureWindows.shared.primary == nil { FixtureWindows.shared.primary = scene }
                        })
                        .background(FixtureWindowOpener())
                        .background(FixtureWindowsAvailable().environment(app.navigator))
                        .task { await runner.run() }
                } else {
                    MobileWindowRoot(app: app, seed: seed)
                }
            } else {
                Text(runner.failure ?? "Starting fixture…")
            }
        } defaultValue: {
            MobileWindowSeed()
        }
        .commands { MobileWindowCommands() }
    }
}

/// The screen's window, or, once a screen asks for Split View (`FixtureWindows.split`), it and a
/// second window side by side as iPadOS draws them: each a whole window of the app with its own
/// navigator, at half the width. The simulator can't be put in Split View headless, so the two
/// windows share one scene here; everything inside each is what the shipped app shows.
private struct FixturePrimaryWindow: View {
    let app: MobileApp

    var body: some View {
        let split = FixtureWindows.shared.split
        if let width = FixtureWindows.shared.frameWidth {
            Color.black.ignoresSafeArea().background(FramedWindow(app: app, width: width))
        } else {
            windows(split)
        }
    }

    private func windows(_ split: MobileWindowSeed?) -> some View {
        HStack(spacing: split == nil ? 0 : SH.Space.xs) {
            MobileRoot(app: app)
                // Rounded beside a split's second window; alone it clips nothing, so a shot keeps
                // the bars the system draws in the safe area (iPhone Duo's side bar).
                .clipShape(BleedClip(clips: split != nil, cornerRadius: SH.Radius.l))
            if let split {
                MobileWindowRoot(app: app, seed: split)
                    .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
            }
        }
        .background(Color.black.ignoresSafeArea())
    }
}

/// A clip that turns off without changing the view's identity (a view that switched between
/// clipped and unclipped would be rebuilt, losing its scroll position and state). Off, it clips
/// nothing, so a background runs on under the bars the system draws in the safe area, such as
/// iPhone Duo's side bar.
private struct BleedClip: Shape {
    var clips: Bool
    var cornerRadius: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        clips ? Path(roundedRect: rect, cornerRadius: cornerRadius) : Path(rect.insetBy(dx: -rect.width, dy: -rect.height))
    }
}

/// The app in its own window of a fixed width, centred in the scene like a Stage Manager window: UIKit lays the window's
/// content, and every sheet it presents, out at that width, while the size class stays the scene's (regular on iPad).
private struct FramedWindow: UIViewRepresentable {
    let app: MobileApp
    let width: CGFloat

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.app = app
        view.width = width
        return view
    }

    /// A new width is the window dragged to another size, as Split View and Slide Over do: UIKit turns the window's content to it
    /// (`FIXTURE_AUTOPILOT=width:…`).
    func updateUIView(_ view: Anchor, context: Context) { view.resize(to: width) }

    final class Anchor: UIView {
        var app: MobileApp?
        var width: CGFloat = 0
        private var window_: UIWindow?
        private var host: UIHostingController<AnyView>?

        func resize(to new: CGFloat) {
            guard new != width, let framed = window_, let scene = framed.windowScene, let host else { width = new; return }
            width = new
            if Double(ProcessInfo.processInfo.environment["FIXTURE_FRAME_WIDTH"] ?? "") != nil {
                host.traitOverrides.horizontalSizeClass = new < 600 ? .compact : .regular
            }
            let target = frame(in: scene)
            UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                framed.frame = target
                framed.layoutIfNeeded()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window_ == nil, let scene = window?.windowScene, let app else { return }
            let framed = UIWindow(windowScene: scene)
            framed.frame = frame(in: scene)
            let host = UIHostingController(rootView: AnyView(MobileRoot(app: app).environment(\.scenePhase, .active)))
            self.host = host
            // Split View and Slide Over's narrow windows are compact; a framed window keeps the scene's class unless told.
            if Double(ProcessInfo.processInfo.environment["FIXTURE_FRAME_WIDTH"] ?? "") != nil {
                host.traitOverrides.horizontalSizeClass = width < 600 ? .compact : .regular
            }
            framed.rootViewController = host
            framed.makeKeyAndVisible()
            window_ = framed
            FixtureWindows.shared.framed = framed
        }

        /// The window's frame in the scene as it is now: a turn of the device moves the window with it.
        private func frame(in scene: UIWindowScene) -> CGRect {
            let bounds = scene.coordinateSpace.bounds
            let edge = ProcessInfo.processInfo.environment["FIXTURE_FRAME_EDGE"]
            let x = edge == "leading" ? 0 : edge == "trailing" ? bounds.width - width : (bounds.width - width) / 2
            return CGRect(x: x, y: 0, width: width, height: bounds.height)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let framed = window_, let scene = framed.windowScene else { return }
            let target = frame(in: scene)
            if framed.frame != target { framed.frame = target }
        }
    }
}

/// Opens more windows for a screen, and closes the ones an earlier run left behind (the system
/// restores a killed app's windows).
@MainActor
@Observable
final class FixtureWindows {
    static let shared = FixtureWindows()

    /// A second window beside the screen's own.
    private(set) var split: MobileWindowSeed?
    /// The width of the one window the app runs in (`FixtureScreen.frameWidth`); nil is the whole scene.
    var frameWidth: CGFloat?
    /// That window, for a screen that resizes it while it runs (as dragging a Stage Manager window's edge does).
    var framed: UIWindow?
    @ObservationIgnored var openWindow: OpenWindowAction?
    @ObservationIgnored var primary: UIWindowScene?
    /// Windows this run opened.
    @ObservationIgnored private(set) var opened: Set<UUID> = []

    /// A real new window: in the simulator's full-screen mode it takes the screen.
    func open(_ route: MobileRoute) {
        let seed = MobileWindowSeed(opening: route)
        opened.insert(seed.id)
        openWindow?(value: seed)
    }

    /// A second window beside the screen's own, as Split View shows it.
    func openBeside(_ route: MobileRoute) {
        split = MobileWindowSeed(opening: route)
    }

    func closeOthers() {
        for session in UIApplication.shared.openSessions where session != primary?.session {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
                print("FIXTURE WINDOW \(error.localizedDescription)")
            }
        }
    }

    /// Waits up to `seconds` for `condition`.
    static func wait(_ name: String = "fixture readiness", seconds: Double,
                     file: StaticString = #fileID, line: UInt = #line, until condition: () -> Bool) async {
        await FixtureCheck.wait("\(name) at \(file):\(line)", seconds: seconds, until: condition)
    }
}

private struct FixtureWindowOpener: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear { FixtureWindows.shared.openWindow = openWindow }
    }
}

/// Prints whether the window offers "Open in new window" (`WindowsAvailable`) as it changes, so a
/// run that folds iPhone Duo can read it: "FIXTURE WINDOWS AVAILABLE true|false".
private struct FixtureWindowsAvailable: View {
    @WindowsAvailable private var available

    var body: some View {
        Color.clear.onChange(of: available, initial: true) { _, available in
            print("FIXTURE WINDOWS AVAILABLE \(available)")
            fflush(stdout)
        }
    }
}

/// Reports the window scene a view lands in.
private struct FixtureSceneProbe: UIViewRepresentable {
    let found: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.found = found
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var found: ((UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { found?(scene) }
        }
    }
}

@MainActor
@Observable
final class FixtureRunner {
    private(set) var app: MobileApp?
    private(set) var failure: String?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var hosts: [FixtureHost] = []
    @ObservationIgnored private let screen: FixtureScreen?
    @ObservationIgnored private let environment = ProcessInfo.processInfo.environment

    init() {
        let name = ProcessInfo.processInfo.environment["FIXTURE_SCREEN"] ?? "home"
        screen = FixtureCatalog.screen(named: name)
        guard let screen else {
            failure = "No fixture screen named \(name). Known: \(FixtureCatalog.all.map(\.name).joined(separator: ", "))"
            print("FIXTURE FAILED \(failure!)")
            return
        }
        FixtureWindows.shared.frameWidth = ProcessInfo.processInfo.environment["FIXTURE_FRAME_WIDTH"].flatMap { Double($0) }.map { CGFloat($0) } ?? screen.frameWidth
        do {
            hosts = try screen.hosts.map { data in
                let host = FixtureHost(data)
                try host.start()
                return host
            }
        } catch {
            FixtureCheck.fail("Starting fixture hosts: \(error)")
        }
        // The hinge the app saw last time on this device: kept across launches as a returning user has it; "forget" is a first launch.
        if ProcessInfo.processInfo.environment["FIXTURE_HINGE_MEMORY"] == "forget" { HingeMemory.forget() }
        // "1": no board picture is kept on disk, as on the app's first launch (UI flows: the Designs tiles draw from nothing).
        if ProcessInfo.processInfo.environment["FIXTURE_COLD_PICTURES"] == "1" { DesignPictures.cache.removeAll() }
        // Drafts live in the standard domain, so what one UI flow left unsent would open the next one's composer.
        for host in hosts {
            let prefix = NativeDraftKey.prefix(host: host.data.id)
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        // A fresh preferences domain per launch, removed first so nothing carries over.
        let suite = "shepherd.ios.fixture"
        let defaults = UserDefaults(suiteName: suite)!
        let lastOrder = defaults.stringArray(forKey: SidebarThreads.sectionOrderKey)
        defaults.removePersistentDomain(forName: suite)
        if let order = environment["FIXTURE_SECTION_ORDER"] {
            defaults.set(order == "keep" ? lastOrder : order.split(separator: ",").map(String.init), forKey: SidebarThreads.sectionOrderKey)
        }
        let records = hosts.map { RemoteHostRecord(id: $0.data.id, name: $0.data.name, address: "127.0.0.1", port: $0.port) }
        defaults.set(RemoteHostRecord.encodeList(records), forKey: MobileHosts.recordsKey)
        // An offline host was last seen a few hours ago (More's and Where it runs' "last seen").
        let seen = Date().addingTimeInterval(-3 * 3_600).timeIntervalSince1970
        defaults.set(Dictionary(uniqueKeysWithValues: hosts.filter { !$0.data.online }.map { ($0.data.id.uuidString, seen) }),
                     forKey: MobileHosts.lastSeenKey)
        // A Mac's fleet id is kept from its last connection, so an offline one is still found among the fleet's Macs.
        defaults.set(Dictionary(uniqueKeysWithValues: hosts.compactMap { host in host.data.fleetID.map { (host.data.id.uuidString, $0.uuidString) } }),
                     forKey: MobileHosts.fleetIDKey)
        let tokens = HostTokens.memory(Dictionary(uniqueKeysWithValues: records.map { ($0.id, FixtureHostData.token) }))
        let appearance = MobileAppearance(defaults: defaults)
        appearance.mode = environment["FIXTURE_SCHEME"] == "light" ? .light : .dark
        // A returning launch has the state each Mac gave last time (`HostStateCache`), the very state it serves now; a first launch has none.
        var stateCache = HostStateCache.none
        if environment["FIXTURE_RESTORED"] == "1", environment["FIXTURE_HINGE_MEMORY"] != "forget" {
            stateCache = HostStateCache(directory: FileManager.default.temporaryDirectory.appending(path: "fixture-host-state", directoryHint: .isDirectory))
            for host in hosts { stateCache.save(host.data.state, for: host.data.id, facts: Self.facts(of: host.data)) }
        }
        let app = MobileApp(hosts: MobileHosts(defaults: defaults, tokens: tokens, clientName: "Shepherd fixture", stateCache: stateCache), appearance: appearance,
                            push: PushManager(defaults: defaults, keychain: .memory(), isFixture: true))
        self.app = app
        if environment["FIXTURE_RESTORED"] == "1", FixtureWindows.shared.frameWidth == nil {
            // A returning launch: the window is where the last one left it before anything is drawn, the hosts not yet asked.
            app.navigator.layout = UIScreen.main.bounds.width >= 600 ? .pad : .phone
            restored = true
            apply(screen, to: app)
        }
    }

    /// What a returning launch knows of a Mac besides its state (`HostFacts`): that it was unreachable, and whether its live agents took images.
    private static func facts(of host: FixtureHostData) -> HostFacts {
        let live = host.threads.values.filter { $0.supportedActions.contains("send") }
        let takesImages = live.isEmpty ? nil : live.contains { $0.supportedActions.contains("sendImages") }
        let failure = host.refusesToken ? RemoteHostFailure(kind: .tokenRefused, detail: "fixture")
            : host.online ? nil : RemoteHostFailure(kind: .unreachable, detail: "fixture")
        return HostFacts(unreachable: failure, takesImages: takesImages)
    }

    /// Where the screen's routes put the navigator.
    private func apply(_ screen: FixtureScreen, to app: MobileApp) {
        app.navigator.tab = screen.tab
        screen.setup?()
        for route in screen.routes { app.navigator.open(route) }
        if let presented = screen.presented { app.navigator.present(presented) }
    }

    func run() async {
        guard let app, let screen, !started else { return }
        started = true
        await FixtureWindows.wait("primary window", seconds: 5) { FixtureWindows.shared.primary != nil }
        FixtureWindows.shared.closeOthers()
        await FixtureWindows.wait("restored windows closed", seconds: 5) { UIApplication.shared.openSessions.count <= 1 }
        app.hosts.setForeground(true)
        if environment["FIXTURE_ORIENTATION"] == "landscape" {
            await FixtureWindows.wait("foreground scene", seconds: 5) { UIApplication.shared.connectedScenes.contains { $0.activationState == .foregroundActive } }
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                    print("FIXTURE ORIENTATION \(error.localizedDescription)")
                }
                await FixtureWindows.wait("landscape orientation", seconds: 5) { scene.effectiveGeometry.interfaceOrientation.isLandscape }
            }
        }
        let online = Set(screen.hosts.filter { $0.online && !$0.refusesToken }.map(\.id))
        await FixtureWindows.wait("expected online hosts connected", seconds: 10) {
            online.allSatisfy { app.hosts.host($0)?.phase.isConnected == true }
        }
        if !restored { apply(screen, to: app) }
        if environment["FIXTURE_SIDEBAR"] == "shown" { app.navigator.padColumns = .all }
        if let ref = app.navigator.selectedThread, online.contains(ref.host) {
            let store = app.threads.store(for: ref)
            await FixtureWindows.wait("selected thread snapshot", seconds: 10) { store.snapshot != nil }
        }
        await screen.prepare?(app)
        try? await Task.sleep(for: .seconds(2))
        screen.verify?(app)
        for host in hosts {
            print("FIXTURE REQUESTS \(host.data.name) \(host.requests.joined(separator: ","))")
        }
        print("FIXTURE READY \(screen.name)")
        fflush(stdout)
        await autopilot(app)
    }

    /// FIXTURE_AUTOPILOT drives the thread's side pane itself, as taps on its buttons do, logging each change's wall-clock time to
    /// FIXTURE_AUTOPILOT_LOG: motion with nothing else touching the app (run-ui-flows.sh).
    ///   pane:<count>:<interval>:<first delay>   opens and closes the pane
    ///   tabs:<count>:<interval>:<first delay>   opens it, then shows each tab in turn
    ///   attach:<count>:<interval>:<first delay> attaches an image to the open thread's composer (the system's picker is another process)
    ///   attachshot:<count>:<interval>:<first delay> the same with a picture that has things in it
    private func autopilot(_ app: MobileApp) async {
        // width:<count>:<interval>:<first delay>, the widths cycling through FIXTURE_AUTOPILOT_WIDTHS (comma separated points)
        let plan = (environment["FIXTURE_AUTOPILOT"] ?? "").split(separator: ":").map(String.init)
        guard plan.count == 4, let count = Int(plan[1]), let interval = Double(plan[2]), let first = Double(plan[3]),
              let path = environment["FIXTURE_AUTOPILOT_LOG"] else { return }
        func log(_ what: String) {
            let line = "\(Date().timeIntervalSince1970) \(what)\n"
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? line.write(toFile: path, atomically: false, encoding: .utf8)
            }
        }
        let pane = app.navigator.sidePane
        try? await Task.sleep(for: .seconds(first))
        switch plan[0] {
        case "pane":
            for _ in 0..<count {
                withSHAnimation(.pane) { pane.isOpen.toggle() }
                log(pane.isOpen ? "open" : "closed")
                try? await Task.sleep(for: .seconds(interval))
            }
        case "width":
            let widths = (environment["FIXTURE_AUTOPILOT_WIDTHS"] ?? "").split(separator: ",").compactMap { Double($0) }
            guard !widths.isEmpty else { return }
            for index in 0..<count {
                let width = widths[index % widths.count]
                FixtureWindows.shared.frameWidth = CGFloat(width)
                log("\(Int(width))")
                try? await Task.sleep(for: .seconds(interval))
            }
        case "tabs":
            withSHAnimation(.pane) { pane.isOpen = true }
            try? await Task.sleep(for: .seconds(interval))
            // Side chat is a tab only while a thread has one.
            let tabs = PadSidePaneTab.allCases.filter { $0 != .sideChat }
            for index in 0..<count {
                let tab = tabs[(index + 1) % tabs.count]
                pane.show(tab)
                log(tab.rawValue)
                try? await Task.sleep(for: .seconds(interval))
            }
        case "attach":
            guard let ref = app.navigator.selectedThread else { return }
            for index in 0..<count {
                log("attach")
                await ComposerStates.shared.state(for: ref).attach([(ThreadFixtures.image(), "flow-\(index + 1).png")])
                try? await Task.sleep(for: .seconds(interval))
            }
        case "attachshot":
            // A picture with things in it (Fixtures/ImageFixtures.swift), so a recording can follow it from composer to bubble.
            guard let ref = app.navigator.selectedThread else { return }
            for index in 0..<count {
                log("attach")
                await ComposerStates.shared.state(for: ref).attach([(ImageFixture.screenshot(width: 600, height: 400), "shot-\(index + 1).png")])
                try? await Task.sleep(for: .seconds(interval))
            }
        default: return
        }
    }
}
