import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

// Settings › Hooks (HooksSettings, HooksSources boards): every hook by event, then the readers and
// every file read. A hook opens Edit.

struct HooksSettings: View {
    @Bindable var model: HooksModel
    /// Settings ▸ Harnesses' rows: the page notes a harness that is on and runs no hooks yet.
    var harnesses: [HostSettings.Harness] = []

    var body: some View {
        // Read on showing; nothing here repeats.
        page.task { model.reload() }
    }

    private var page: some View {
        SettingsPage(title: "Hooks", gap: HarnessSupport.note(.hooks, among: harnesses)) {
            if let gap = HarnessSupport.hooksGap(among: harnesses) { SettingsNote(text: gap) }
            if let problem = model.snapshot?.settingsProblem ?? model.problem {
                SettingsGroup(title: "") { SettingsRow(title: "", problem: problem) { EmptyView() } }
            }
            if model.snapshot == nil {
                if model.problem == nil {
                    SettingsGroup(title: "") { SettingsRow(title: "Reading hooks files…") { EmptyView() } }
                }
            } else {
                SettingsGroup(title: "Yours", links: [SettingsLink("Add hook") { model.add(spaceRoot: model.spaceFilter) }]) {
                    if let root = model.spaceFilter {
                        SettingsRow(title: "This Mac’s hooks and \((root as NSString).lastPathComponent)’s") {
                            Button("Show every space") { model.spaceFilter = nil }.buttonStyle(.sh(.secondary, size: .s))
                        }
                    }
                    if model.groups.isEmpty {
                        SettingsRow(title: "No hooks yet") { EmptyView() }
                    }
                    ForEach(model.groups) { group in
                        ForEach(group.rows) { row in
                            SettingsRow(title: row.command, subtitle: "\(group.label) · \(row.matcherIsAny ? "any tool" : row.matcher)") {
                                HStack(spacing: AppLayout.settingsControlsSpacing) {
                                    SettingsValue(text: row.source)
                                    Toggle(row.on ? "Turn off \(row.command)" : "Turn on \(row.command)",
                                           isOn: Binding(get: { row.on }, set: { model.setOn(row, $0) }))
                                        .labelsHidden().toggleStyle(.shSwitch)
                                        .disabled(row.locked)
                                        .help(row.lockHelp ?? "")
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { if let entry = model.entry(slot: row.id) { model.edit(entry) } }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction(named: "Edit hook") { if let entry = model.entry(slot: row.id) { model.edit(entry) } }
                        }
                    }
                }
                SettingsGroup(title: "Also read from", footnote: "All matching hooks run, including those in the space.") {
                    SettingsRow(title: ".claude/settings.json", subtitle: "Home folder and each space, plus .claude/settings.local.json in spaces") {
                        SettingsSwitch(label: "Read hooks from .claude/settings.json", isOn: Binding(get: { model.readers.claude }, set: { model.setReader(.claude, $0) }))
                    }
                    SettingsRow(title: ".codex/hooks.json", subtitle: "Home folder and each space, including .codex/config.toml") {
                        SettingsSwitch(label: "Read hooks from .codex/hooks.json and .codex/config.toml", isOn: Binding(get: { model.readers.codex }, set: { model.setReader(.codex, $0) }))
                    }
                    ForEach(model.sections) { section in
                        ForEach(section.files) { file in
                            SettingsRow(title: file.shownPath, subtitle: [file.count, file.state].joined(separator: " · "),
                                        dot: file.tone == .ok ? .on : file.tone == .failed ? .bad : .off) {
                                if let action = file.action {
                                    Button(hookFileActionTitle(action)) { model.act(action, on: file, root: section.root) }
                                        .buttonStyle(.sh(.secondary, size: .s))
                                }
                            }
                        }
                    }
                }
            }
        }
        .hookSheets(model)
    }
}

extension View {
    /// The Edit sheet a hooks page opens.
    func hookSheets(_ model: HooksModel) -> some View {
        modifier(HookSheets(model: model))
    }
}

private struct HookSheets: ViewModifier {
    @Bindable var model: HooksModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.editor) { editor in
                HookEditSheet(editor: editor, model: model) { model.editor = nil }
            }
    }
}

/// An event's heading and its hooks' card.
struct HookGroupView: View {
    let group: HookEventGroup
    let sourceWidth: CGFloat
    let model: HooksModel

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                Text(group.label).font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).accessibilityAddTraits(.isHeader)
                Text(group.event).font(.sh(.mono)).foregroundStyle(Color.sh.textTertiary)
            }
            .padding(.horizontal, SH.Space.xs)
            SHGroupCard(radius: SHCardRowMetrics.settingsCardRadius) {
                ForEach(group.rows) { row in
                    HookRow(row: row, sourceWidth: sourceWidth) {
                        if let entry = model.entry(slot: row.id) { model.edit(entry) }
                    } setOn: { model.setOn(row, $0) }
                }
            }
        }
    }
}

/// One hook: matcher chip, command (opens Edit), where it's from, and its switch.
struct HookRow: View, Equatable {
    let row: HookRowValue
    let sourceWidth: CGFloat
    let open: () -> Void
    let setOn: (Bool) -> Void
    @State private var hovered = false

    static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.sourceWidth == b.sourceWidth }

    var body: some View {
        HStack(spacing: SH.Space.l) {
            HookMatcherChip(text: row.matcher, any: row.matcherIsAny)
            Button(action: open) {
                Text(row.command).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(row.command)
            .accessibilityLabel("Edit hook: \(row.command)")
            Text(row.source).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1).truncationMode(.middle)
                .frame(width: sourceWidth, alignment: .trailing)
            Toggle(row.on ? "Turn off \(row.command)" : "Turn on \(row.command)", isOn: Binding(get: { row.on }, set: setOn))
                .labelsHidden().toggleStyle(.shSwitch)
                .disabled(row.locked)
                .help(row.lockHelp ?? "")
        }
        .padding(.leading, SH.Space.xl).padding(.trailing, SH.Space.l)
        .frame(minHeight: AppLayout.hooksRowHeight)
        .background(hovered ? Color.sh.bgHover : Color.clear)
        .onHover { hovered = $0 }
    }
}

struct HookMatcherChip: View {
    let text: String
    let any: Bool

    var body: some View {
        Text(text).font(.sh(.micro)).foregroundStyle(any ? Color.sh.textTertiary : Color.sh.textPrimary).lineLimit(1)
            .padding(.horizontal, SH.Space.s).frame(height: AppLayout.hooksChipHeight)
            .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.xs))
            .shBorder(Color.sh.lineStrong, in: RoundedRectangle(cornerRadius: SH.Radius.xs), dash: any ? [SH.Space.xs, SH.Space.xxs] : [])
            .fixedSize()
            .help("Matcher")
            .accessibilityLabel("Matcher \(text)")
    }
}

/// A file row's action, in its words.
private func hookFileActionTitle(_ action: HookFileRow.Action) -> String {
    switch action {
    case .openFile: "Open file"
    }
}

// MARK: A space's Hooks tab (HooksSpace board)

struct HooksSpacePage: View {
    @Bindable var model: HooksModel
    let root: String
    var openSettings: () -> Void

    var body: some View {
        // ponytail: one space's rows are filtered here per render (a handful of hooks); cache per root in the model if a space grows long.
        let space = model.space(root)
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                HStack {
                    Text("Files in this space").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                    Spacer(minLength: 0)
                    Button { model.add(spaceRoot: root) } label: { Label("Add hook", systemImage: "plus") }.buttonStyle(.sh(.secondary, size: .m))
                }
                HStack(alignment: .top, spacing: SH.Space.l) {
                    ForEach(space.files) { file in
                        VStack(alignment: .leading, spacing: SH.Space.xxs) {
                            Text(file.shownPath).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                            Text(file.state == "Loaded" ? file.count : file.state)
                                .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(2)
                            if let action = file.action {
                                Button(hookFileActionTitle(action)) { model.act(action, on: file, root: root) }.buttonStyle(.shLink)
                            }
                        }
                        .padding(.horizontal, SH.Space.l).padding(.vertical, SH.Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                        .shBorder(Color.sh.lineSubtle, radius: SH.Radius.m)
                        .opacity(file.dimmed ? AppLayout.hooksOffOpacity : 1)
                    }
                }
            }
            if model.snapshot == nil {
                Text(model.problem ?? "Reading hooks files…").font(.sh(.ui)).foregroundStyle(Color.sh.textTertiary)
            } else if space.groups.isEmpty {
                Text("No hooks in this space.").font(.sh(.ui)).foregroundStyle(Color.sh.textTertiary)
            }
            ForEach(space.groups) { group in
                HookGroupView(group: group, sourceWidth: AppLayout.hooksSpaceSourceWidth, model: model)
            }
            if space.macCount > 0 {
                HStack(spacing: SH.Space.xs) {
                    Text(space.macCount == 1 ? "1 hook on this Mac also runs in this space." : "\(space.macCount) hooks on this Mac also run in this space.")
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    Button("Settings › Hooks", action: openSettings).buttonStyle(.shLink(font: .sh(.caption)))
                }
            }
        }
        .hookSheets(model)
        .task { model.reload() }
    }
}
