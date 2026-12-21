import AppKit
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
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

/// Which way a row's trailing chevron points: ⌄ opens a menu or picker, › opens something beside the thread.
enum DetailsChevron { case down, right }

/// One of the card's flat rows (`.gtc-r`): a 16pt glyph column, the label in `ui` medium, then a quiet value and the chevron.
struct DetailsRow<Value: View>: View {
    let symbol: String
    let label: String
    var mono = false
    var chevron: DetailsChevron?
    @ViewBuilder var value: () -> Value

    var body: some View {
        HStack(spacing: AppLayout.detailsRowGap) {
            Image(systemName: symbol)
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .frame(width: AppLayout.branchCardGlyph, height: AppLayout.branchCardGlyph)
                .accessibilityHidden(true)
            Group {
                if mono {
                    Text(label).font(.sh(.mono, weight: .medium)).truncationMode(.middle)
                } else {
                    Text(label).font(.sh(.ui, weight: .medium))
                }
            }
            .foregroundStyle(Color.sh.textPrimary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: SH.Space.s) { value() }
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .fixedSize()
            if let chevron {
                // A row's direction is fixed for it: one chevron turned, never a renamed symbol.
                SHTurningChevron(isOpen: chevron == .down, closed: .right, open: .down)
                    .font(.sh(.micro))
                    .foregroundStyle(Color.sh.textTertiary)
                    .frame(width: AppLayout.detailsChevronWidth)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, AppLayout.detailsRowInset)
        .frame(maxWidth: .infinity, minHeight: AppLayout.detailsRowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

extension DetailsRow where Value == EmptyView {
    init(symbol: String, label: String, mono: Bool = false, chevron: DetailsChevron? = nil) {
        self.init(symbol: symbol, label: label, mono: mono, chevron: chevron) { EmptyView() }
    }
}

/// A row that is a menu: the row as its label, the system menu under it.
struct DetailsMenuRow<Value: View, Items: View>: View {
    let row: DetailsRow<Value>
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

/// The hairline between the card's groups (`.gtc-sep`): a line with the card's padding above and under it.
struct DetailsSeparator: View {
    var body: some View {
        Rectangle().fill(Color.sh.lineSubtle).frame(height: 1)
            .padding(.vertical, SH.Space.s)
            .accessibilityHidden(true)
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
            DetailsMenuRow(row: DetailsRow(symbol: "desktopcomputer", label: location.mac, chevron: .down) {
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
            DetailsMenuRow(row: DetailsRow(symbol: "arrow.up.right.square", label: "Open in \(current.name)", chevron: .down),
                           help: "Open \((directory as NSString).lastPathComponent) in \(current.name)") {
                ForEach(apps) { app in
                    Button(app.name) { opener.open(directory, app) }
                }
            }
        } else {
            DetailsRow(symbol: "desktopcomputer", label: location.mac) {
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

/// The card's subagents group: "3 subagents" with what they are doing, ⌄ folds the rows; then a
/// row per run joined by tree lines, each with its state in words. Reads the store's tray itself,
/// so a child's tool call redraws this group and not the card around it.
struct ThreadDetailsSubagentSection: View {
    let subagents: ThreadDetailsSubagents
    let state: SubagentTrayState
    /// The thread is on screen: its rows take commands.
    let active: Bool

    var body: some View {
        if let tray = subagents.store.tray {
            let enabled = active && subagents.store.supports("subagents")
            VStack(alignment: .leading, spacing: 0) {
                Button { withSHAnimation(.disclosure) { state.collapsed.toggle() } } label: {
                    HStack(spacing: AppLayout.detailsRowGap) {
                        Image(systemName: "person.2")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .frame(width: AppLayout.branchCardGlyph, height: AppLayout.branchCardGlyph)
                            .accessibilityHidden(true)
                        Text(tray.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.summary(tray)).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1).fixedSize()
                        SHTurningChevron(isOpen: !state.collapsed, closed: .right, open: .down)
                            .font(.sh(.micro)).foregroundStyle(Color.sh.textTertiary)
                            .frame(width: AppLayout.detailsChevronWidth)
                    }
                    .padding(.horizontal, AppLayout.detailsRowInset)
                    .frame(maxWidth: .infinity, minHeight: AppLayout.detailsRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.shRow(radius: SH.Radius.m))
                .accessibilityValue(state.collapsed ? "hidden" : "shown")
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
                        .padding(.leading, AppLayout.detailsSubagentIndent)
                        .frame(maxWidth: .infinity, minHeight: SH.Height.controlS, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.shRow(radius: SH.Radius.m))
            }
        }
        if state.expanded, tray.rows.count > AppLayout.trayExpandedMaxRows {
            // A workflow of hundreds of runs scrolls inside the card, building only the rows on screen.
            ScrollView { LazyVStack(spacing: 0) { list } }
                .frame(height: CGFloat(AppLayout.trayExpandedMaxRows) * AppLayout.detailsSubagentRowHeight)
        } else {
            VStack(spacing: 0) { list }
        }
    }

    /// The header's words: what the live runs are doing ("2 running"), else how they ended ("All done").
    static func summary(_ tray: NativeSubagentTray) -> String {
        if tray.allDone {
            let text = tray.tally.map(\.text).joined(separator: " · ")
            return text.prefix(1).uppercased() + text.dropFirst()
        }
        return tray.tally.first?.text ?? ""
    }
}

/// One run (`.gtc-sub`): its name and state in words on the first line, its role and what it is
/// doing (or did) under it, hung from the tree line. A click opens it in the right column; its
/// context menu holds Steer, Pause, Stop.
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
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: AppLayout.detailsRowGap) {
                    Text(row.name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    state.font(.sh(.caption)).lineLimit(1).fixedSize()
                }
                (Text(row.role.map { $0 + " " } ?? "").foregroundStyle(Color.sh.textTertiary)
                    + Text(Self.detail(row.line)).foregroundStyle(Color.sh.textSecondary))
                    .font(.sh(.caption)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, SH.Space.xs + 1)
            .padding(.leading, AppLayout.detailsSubagentIndent)
            .padding(.trailing, AppLayout.detailsRowInset)
            .background(alignment: .topLeading) { DetailsTreeLine(last: last) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .help("Open \(row.name) beside the thread")
        .accessibilityLabel(row.accessibilityLabel)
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

    /// The run's state in words: a live run's time, else what it waits on or how it ended. Only a failure has a color.
    @ViewBuilder private var state: some View {
        switch row.phase {
        case .running:
            if let since = row.since { SHElapsedText(since: Date(timeIntervalSince1970: since / 1000)).foregroundStyle(Color.sh.textTertiary) }
            else { Text("Running").foregroundStyle(Color.sh.textTertiary) }
        case .failed: Text(nativeRunPhaseLabel(.failed)).foregroundStyle(AgentState.failed.textColor)
        default: Text(nativeRunPhaseLabel(row.phase)).foregroundStyle(Color.sh.textTertiary)
        }
    }

    /// What the run is doing or did, after its role: "Editing NativeThreadPresentation.swift".
    static func detail(_ line: NativeTrayRow.Line) -> String {
        switch line {
        case .working(let verb, let subject, _): [verb, subject].compactMap { $0 }.joined(separator: " ")
        case .waiting(let text), .result(let text), .failed(let text): text
        case .asked(let question): question.isEmpty ? "Asked its parent" : question
        }
    }
}

/// The tree line a run hangs from (`.gtc-sub::before/::after`): down the glyph column's middle, a
/// tick to the row's name, and on the last run a corner where the line ends.
private struct DetailsTreeLine: View {
    let last: Bool

    var body: some View {
        let x = AppLayout.detailsRowInset + AppLayout.branchCardGlyph / 2
        let tick = AppLayout.detailsTreeTick
        Canvas { context, size in
            var path = Path()
            if last {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: tick - AppLayout.detailsTreeCorner))
                path.addQuadCurve(to: CGPoint(x: x + AppLayout.detailsTreeCorner, y: tick), control: CGPoint(x: x, y: tick))
                path.addLine(to: CGPoint(x: x + AppLayout.detailsTreeArm, y: tick))
            } else {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                path.move(to: CGPoint(x: x, y: tick))
                path.addLine(to: CGPoint(x: x + AppLayout.detailsTreeArm, y: tick))
            }
            context.stroke(path, with: .color(Color.sh.lineSubtle), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}
