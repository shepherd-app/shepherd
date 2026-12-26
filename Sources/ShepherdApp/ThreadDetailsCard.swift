import AppKit
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdSidebar
import ShepherdUI

// The thread details card (ThreadDetailsCard board, `GlassBranchCard`): one card floating at the
// thread's top right with where the thread runs, its branch, then its subagents. Flat rows of a
// glyph, a label and a quiet value or chevron, in groups split by hairlines; no header and no
// filled buttons. The subagents live here on the Mac, not in a tray above the composer; a row
// opens its run in the right column.

/// The thread's subagents as the card lists them: the thread's store (its tray and runs) and
/// what a row does.
struct ThreadDetailsSubagents {
    let store: NativeThreadStore
    let actions: SubagentActions

    /// The composer drops finished runs on the next prompt. The card, like the Subagents tab,
    /// keeps every run inspectable. Reuse the store's rows when the current tray covers them all.
    static func tray(for runs: [ChildRun], current: NativeSubagentTray?) -> NativeSubagentTray? {
        guard !runs.isEmpty else { return nil }
        if let current, current.rows.count == runs.count { return current }
        return NativeSubagentTray(runs)
    }

    init(store: NativeThreadStore, inspect: @escaping (ChildRun) -> Void, steer: ((ChildRun) -> Void)?) {
        self.store = store
        actions = SubagentActions(
            inspect: inspect,
            command: { [store] run, action, text, mode in
                Task { await store.subagentCommand(runID: run.runID, action: action, text: text, mode: mode) }
            },
            steer: steer)
    }
}

/// Where the thread runs, the card's first group: the Mac and, on this Mac, the folder that
/// Open in opens.
struct ThreadDetailsLocation: Equatable {
    /// "This Mac", or the other Mac's name.
    var mac: String
    /// The thread's folder on this Mac; nil for a thread on another Mac.
    var directory: String?
}

extension EnvironmentValues {
    /// The thread details card lists this thread's subagents, so the composer docks no tray.
    @Entry var subagentsInDetailsCard = false
}

// MARK: Rows

/// A row that is a menu: the row as its label, the system menu under it.
struct DetailsMenuRow<Value: View, Items: View>: View {
    let row: SHDetailsRow<Value>
    var help: String
    @ViewBuilder var items: () -> Items

    var body: some View {
        Menu { items() } label: { row }
            .menuStyle(.button)
            .buttonStyle(.shRow(radius: SH.Radius.m))
            .menuIndicator(.hidden)
            .help(help)
    }
}

// MARK: Where it runs

/// The first group: the Mac (with Worktree or Your checkout) and Open in, which opens the folder in an app.
struct ThreadDetailsLocationGroup: View {
    let location: ThreadDetailsLocation
    /// A worktree Shepherd made (Worktree), your own checkout (Your checkout), or no git (nil).
    let worktree: Bool?
    @Environment(\.threadDetailsOpener) private var opener

    var body: some View {
        let kind = worktree.map { $0 ? "Worktree" : "Your checkout" }
        if let directory = location.directory {
            DetailsMenuRow(row: SHDetailsRow(symbol: "desktopcomputer", label: location.mac, chevron: .down) {
                if let kind { Text(kind) }
            }, help: directory) {
                Button("Show in Finder") { opener.showInFinder(directory) }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString((directory as NSString).expandingTildeInPath, forType: .string)
                }
            }
            let apps = opener.apps(directory)
            let current = opener.current(directory, apps)
            // The row opens the folder in the app last picked; ⌄ picks another, which it remembers.
            DetailsMenuRow(row: SHDetailsRow(symbol: "arrow.up.right.square", label: "Open in \(current.name)", chevron: .down),
                           help: "Open \((directory as NSString).lastPathComponent) in \(current.name)") {
                ForEach(apps) { app in
                    Button(app.name) { opener.open(directory, app) }
                }
            }
        } else {
            SHDetailsRow(symbol: "desktopcomputer", label: location.mac) {
                if let kind { Text(kind) }
            }
        }
    }
}

/// An app a checkout folder opens in.
struct CheckoutApp: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var url: URL
}

/// What Open in offers and does. The live one reads Launch Services and the person's last pick; previews pass a fixed list.
struct ThreadDetailsOpener: Sendable {
    var apps: @MainActor @Sendable (String) -> [CheckoutApp]
    var current: @MainActor @Sendable (String, [CheckoutApp]) -> CheckoutApp
    var open: @MainActor @Sendable (String, CheckoutApp) -> Void
    var showInFinder: @MainActor @Sendable (String) -> Void

    static let finderID = "com.apple.finder"
    private static let finder = CheckoutApp(id: finderID, name: "Finder", url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))

    /// Read once a launch: Launch Services is slow to ask, and the card draws often.
    @MainActor private static var installed: [CheckoutApp]?

    /// Finder, Terminal, Xcode, then the installed text editors, one per app.
    @MainActor static func installedApps() -> [CheckoutApp] {
        if let installed { return installed }
        let workspace = NSWorkspace.shared
        let fixed = [finderID, "com.apple.Terminal", "com.apple.dt.Xcode"].compactMap { workspace.urlForApplication(withBundleIdentifier: $0) }
        var seen = Set<String>()
        let apps = (fixed + EditorOpener.installedEditors()).compactMap { url -> CheckoutApp? in
            guard let id = Bundle(url: url)?.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return CheckoutApp(id: id, name: EditorOpener.name(of: url), url: url)
        }
        installed = apps
        return apps
    }

    /// The live opener: the folder pick is kept beside the file types' picks (`AppSettings.checkoutType`), else the Files
    /// editor, else Finder.
    static let live = ThreadDetailsOpener(
        apps: { _ in installedApps() },
        current: { _, apps in
            let settings = AppSettings.shared
            let picked = settings.editorsByType[AppSettings.checkoutType] ?? settings.editor
            return apps.first { $0.id == picked } ?? apps.first { $0.id == finderID } ?? finder
        },
        open: { directory, app in
            AppSettings.shared.editorsByType[AppSettings.checkoutType] = app.id
            let url = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath, isDirectory: true)
            Task {
                do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration()) }
                catch { ShepherdLog.warning("Could not open \(url.path) in \(app.name): \(error)") }
            }
        },
        showInFinder: { directory in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)])
        })

    /// Opens nothing (previews): a fixed list, Xcode first.
    static let preview = ThreadDetailsOpener(
        apps: { _ in [CheckoutApp(id: "com.apple.dt.Xcode", name: "Xcode", url: URL(fileURLWithPath: "/Applications/Xcode.app")), finder] },
        current: { _, apps in apps[0] }, open: { _, _ in }, showInFinder: { _ in })
}

extension EnvironmentValues {
    /// What the card's Open in offers: the live apps in the app, a fixed list in previews.
    @Entry var threadDetailsOpener: ThreadDetailsOpener = .live
}

// MARK: Subagents

/// The card's subagents group: "3 subagents" with what they are doing, the chevron folds the rows; then a row per run joined by
/// tree lines. Reads the store's tray itself, so a child's tool call redraws this group and not the card around it.
struct ThreadDetailsSubagentSection: View {
    let subagents: ThreadDetailsSubagents
    let state: SubagentTrayState
    /// The thread is on screen: its rows take commands.
    let active: Bool

    var body: some View {
        if let tray = ThreadDetailsSubagents.tray(for: subagents.store.subagents, current: subagents.store.tray) {
            let enabled = active && subagents.store.supports("subagents")
            VStack(alignment: .leading, spacing: 0) {
                SHDetailsSubagentsHeader(title: tray.title, summary: tray.detailsSummary, collapsed: state.collapsed) {
                    withSHAnimation(.disclosure) { state.collapsed.toggle() }
                }
                if !state.collapsed {
                    rows(tray, enabled: enabled)
                }
            }
        }
    }

    @ViewBuilder private func rows(_ tray: NativeSubagentTray, enabled: Bool) -> some View {
        let items = SubagentTrayLayout.items(tray.rows, expanded: state.expanded)
        let runs = subagents.store.subagents
        let lastRun = tray.rows.count <= NativeSubagentTray.shownRows || state.expanded ? tray.rows.last?.id : nil
        let list = ForEach(items) { item in
            switch item {
            case .run(let row):
                if let run = runs.first(where: { $0.id == row.id }) {
                    ThreadDetailsSubagentRow(row: row, run: run, last: row.id == lastRun, enabled: enabled, actions: subagents.actions)
                }
            case .more(let hidden, let expanded):
                Button { withSHAnimation(.disclosure) { state.expanded.toggle() } } label: {
                    Text(expanded ? "Show fewer" : "Show \(hidden) more")
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                        .padding(.leading, SHDetailsCardMetrics.subagentIndent)
                        .frame(maxWidth: .infinity, minHeight: SH.Height.controlS, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.shRow(radius: SH.Radius.m))
            }
        }
        if state.expanded, tray.rows.count > AppLayout.trayExpandedMaxRows {
            // A workflow of hundreds of runs scrolls inside the card, building only the rows on screen.
            ScrollView { LazyVStack(spacing: 0) { list } }
                .frame(height: CGFloat(AppLayout.trayExpandedMaxRows) * SHDetailsCardMetrics.subagentRowHeight)
        } else {
            VStack(spacing: 0) { list }
        }
    }
}

/// One run: a click opens it in the right column; its context menu holds Steer, Pause, Stop.
struct ThreadDetailsSubagentRow: View {
    let row: NativeTrayRow
    let run: ChildRun
    /// The tree line ends at this row.
    let last: Bool
    let enabled: Bool
    let actions: SubagentActions

    var body: some View {
        let live = nativeRunPhase(run).isLive
        let words = nativeRunSteerWords(run)
        let steer = { (actions.steer ?? actions.inspect)(run) }
        Button { actions.inspect(run) } label: {
            SHDetailsSubagentRow(row.detailsValue, last: last)
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .help("Open \(row.name) beside the thread")
        .contextMenu {
            Button("Open") { actions.inspect(run) }
            if live { Button(words.verb, action: steer).disabled(!enabled) }
            ForEach(nativeRunControls(run), id: \.self) { control in
                Button(control.title, role: control == .stop ? .destructive : nil) { actions.command(run, control.action, nil, nil) }
                    .disabled(!enabled)
            }
        }
        .accessibilityActions {
            if enabled {
                if live { Button(words.verb, action: steer) }
                ForEach(nativeRunControls(run), id: \.self) { control in
                    Button(control.title) { actions.command(run, control.action, nil, nil) }
                }
            }
        }
    }
}
