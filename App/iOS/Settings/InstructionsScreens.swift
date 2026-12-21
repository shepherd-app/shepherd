import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

// Settings ▸ Instructions (AGENTS.md) and Settings ▸ Pi (APPEND_SYSTEM.md) share
// the same editor and history (`instructions.v1`; never pi's ~/.pi/agent). They are the
// fleet's: one copy, edited through the first Mac that answers, and the Macs' own sync carries a
// save to every other Mac, so these screens have no host to pick and nothing to fan out.
// `ClientInstructions` holds every rule; these screens draw it.

/// Settings ▸ Instructions: the phone's page, or the iPad's editor beside Settings' list.
struct InstructionsScreen: View {
    var file: InstructionFile?
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.settingsColumn) private var inColumn

    var body: some View {
        let store = SettingsStore.of(hosts)
        Group {
            if sizeClass == .regular {
                InstructionsPadPage(store: store, file: file ?? .agents)
                    .toolbar(removing: .title)
            } else if let file {
                InstructionsEditorScreen(file: file)
            } else {
                InstructionsPhonePage(store: store)
                    .toolbar(removing: .title)
            }
        }
        .background(Color.sh.bgWindow)
        .navigationTitle(file?.fileName ?? "Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !inColumn { await store.watch() } }
    }
}

// MARK: iPhone

private struct InstructionsPhonePage: View {
    let store: SettingsStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                SettingsHeading("Instructions")
                SettingsLead(InstructionsCopy.readOrderNote(.agents)).padding(.top, -MobileLayout.settingsLeadPull)
                InstructionsFileSection(store: store, file: .agents)
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.bottom, MobileLayout.sectionSpacing)
            .frame(maxWidth: MobileLayout.homeMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await store.refresh() }
    }
}

/// Compact layouts keep Restore beside the file link; wide editors have a History popover.
struct InstructionsFileSection: View {
    let store: SettingsStore
    let file: InstructionFile
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let model = store.instructions
        let hosts = store.hosts
        SettingsSection(file == .agents ? "Shared across the fleet" : "System prompt · Pi only") {
            if let problem = model.historyProblem(in: hosts) {
                SHBanner(.failed, title: problem)
            } else if let problem = model.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { model.dismissProblem() }.buttonStyle(.settingsPill)
                }
            }
            if model.edited(in: hosts) != nil {
                SettingsCard {
                    Button { navigator.open(.settings(.instructionsFile(file))) } label: {
                        InstructionsFileRow(file: file, note: InstructionsPresentation.fileNote(file, text: model.text(file, in: hosts), sentence: true),
                                            edited: model.isEdited(file))
                    }
                    .buttonStyle(.shRow(radius: 0))
                }
            } else {
                InstructionsUnavailable(model: model, hosts: hosts)
            }
        }
        let saves = model.history(file, in: hosts).dropFirst().prefix(MobileLayout.instructionsHistoryPerFile)
        if sizeClass != .regular, !saves.isEmpty {
            SettingsSection("History") {
                SettingsCard {
                    ForEach(saves, id: \.id) { entry in
                        InstructionsSaveRow(file: file, entry: entry) { Task { await model.restore(entry, in: hosts) } }
                    }
                }
            }
        }
    }
}

/// One earlier save (MobileInstructions' History): the file over when it was saved, and Restore.
private struct InstructionsSaveRow: View {
    let file: InstructionFile
    let entry: InstructionHistoryEntry
    let restore: () -> Void

    var body: some View {
        HStack(spacing: SH.Space.l) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(file.fileName).font(.shMono(SHTextStyle.ui.size)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                Text("Saved " + InstructionsPresentation.historyDate(entry.savedAt))
                    .font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Restore", action: restore).buttonStyle(.settingsLink)
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, SH.Space.xs)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.settingsRowHeight, alignment: .leading)
    }
}

/// A file's row: a page glyph, the file (mono 15) over what it is and its size, "edited" while a draft
/// waits, and a chevron.
private struct InstructionsFileRow: View {
    let file: InstructionFile
    let note: String
    let edited: Bool

    var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            Image(systemName: "doc.text")
                .font(.shSans(MobileLayout.settingsGlyphSize, .regular))
                .foregroundStyle(sh.textSecondary)
                .frame(width: MobileLayout.settingsLeadingWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(file.fileName)
                    .font(.shMono(SHTextStyle.ui.size, .medium))
                    .foregroundStyle(sh.textPrimary)
                    .lineLimit(1)
                Text(note)
                    .font(.shSans(MobileLayout.settingsCaptionSize))
                    .foregroundStyle(sh.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if edited {
                Text("edited").font(.shSans(MobileLayout.settingsCaptionSize)).foregroundStyle(sh.lanternText)
            }
            SettingsChevron()
        }
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .padding(.vertical, MobileLayout.settingsRowPadding)
        .frame(maxWidth: .infinity, minHeight: MobileLayout.instructionsFileRowHeight, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// In place of the files when no Mac's can be read: why.
private struct InstructionsUnavailable: View {
    let model: ClientInstructions
    let hosts: [SettingsHost]

    var body: some View {
        if hosts.isEmpty {
            SettingsFootnote("Add a Mac in Settings ▸ Fleet to start.")
        } else if hosts.contains(where: { model.files(of: $0) == .checking }) {
            SHBusyLabel("Reading the instructions…").frame(maxWidth: .infinity)
        } else if hosts.allSatisfy({ !$0.isConnected }) {
            SettingsFootnote("No Mac is online. The instructions show here once one is back.")
        } else if let reason = hosts.lazy.compactMap({ model.files(of: $0) }).compactMap({ if case .failed(let reason) = $0 { reason } else { nil } }).first {
            SettingsFootnote(reason, tone: .failed)
        } else {
            SettingsFootnote("Your Macs' Shepherd is too old to share instructions. Update it to edit them here.")
        }
    }
}

/// The phone's editor (MobileInstructionsEdit): the file under an inline header naming it and
/// saying it is the fleet's ("the fleet · edited"), Save trailing, and the key row over the keyboard.
private struct InstructionsEditorScreen: View {
    let file: InstructionFile
    @Environment(MobileHosts.self) private var hosts
    @State private var focus = InstructionsEditorFocus()

    var body: some View {
        let store = SettingsStore.of(hosts)
        let model = store.instructions
        let settingsHosts = store.hosts
        let isEdited = model.isEdited(file)
        Group {
            if model.edited(in: settingsHosts) != nil {
                InstructionsTextEditor(
                    text: Binding(get: { model.text(file, in: settingsHosts) }, set: { model.setText($0, file: file, in: settingsHosts) }),
                    saved: model.saved(file, in: settingsHosts) ?? "",
                    metrics: .phone, focus: focus, accessibilityLabel: file.fileName
                )
            } else {
                ScrollView {
                    InstructionsUnavailable(model: model, hosts: settingsHosts)
                        .padding(MobileLayout.gutter)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Group {
                if let problem = model.historyProblem(in: settingsHosts) {
                    SHBanner(.failed, title: problem)
                } else if let problem = model.problem {
                    SHBanner(.failed, title: problem) {
                        Button("OK") { model.dismissProblem() }.buttonStyle(.settingsPill)
                    }
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.s)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if focus.editing { InstructionsKeyRow(focus: focus) }
        }
        .background(Color.sh.bgWindow)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { Group {
                VStack(spacing: SH.Space.xxs / 2) {
                    Text(file.fileName)
                        .font(.shBarMono(SHTextStyle.ui.size, .semibold))
                        .foregroundStyle(Color.sh.textPrimary)
                    Text(InstructionsCopy.scope + (isEdited ? " · edited" : ""))
                        .font(.shBarSans(MobileLayout.settingsCaptionSize))
                        .foregroundStyle(Color.sh.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }.shBarTitleType() }
            ToolbarItem(placement: .confirmationAction) {
                if model.busy {
                    SHBusyLabel("Saving…")
                } else {
                    Button("Save") { Task { await model.save(file, in: settingsHosts) } }
                        .buttonStyle(.glassProminent)
                        .tint(Color.sh.primary)
                        .disabled(!isEdited)
                }
            }
        }
        .shAnimation(.content, value: model.problem)
    }
}

// MARK: iPad

/// The iPad's editor, scoped to the file selected in Settings.
private struct InstructionsPadPage: View {
    let store: SettingsStore
    let file: InstructionFile
    @State private var focus = InstructionsEditorFocus()
    @State private var showsHistory = false

    var body: some View {
        let model = store.instructions
        let hosts = store.hosts
        let snapshot = model.edited(in: hosts).flatMap { model.files(of: $0).snapshot }
        VStack(spacing: 0) {
            let title = file == .agents ? "Instructions" : "Pi"
            let buttons = actions(model, hosts: hosts, historyAvailable: snapshot != nil && snapshot?.historyProblem == nil)
            ViewThatFits(in: .horizontal) {
                PadColumnBar(title: title, subtitle: InstructionsCopy.padNote, inset: MobileLayout.settingsPadPageInset) {
                    buttons
                }
                VStack(alignment: .leading, spacing: SH.Space.s) {
                    PadColumnBar(title, inset: 0)
                    Text(InstructionsCopy.padNote)
                        .shText(.caption)
                        .foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    buttons.buttonBorderShape(.capsule)
                }
                .padding(.horizontal, MobileLayout.settingsPadPageInset)
                .padding(.bottom, SH.Space.s)
            }
        VStack(alignment: .leading, spacing: MobileLayout.instructionsPadSpacing) {
            if let problem = snapshot?.historyProblem {
                SHBanner(.failed, title: problem)
            } else if let problem = model.problem {
                SHBanner(.failed, title: problem) {
                    Button("OK") { model.dismissProblem() }.buttonStyle(.settingsPill)
                }
            }
            if let snapshot {
                editor(model, hosts: hosts, path: snapshot.path(of: file))
                if !focus.editing {
                    InstructionsReadOrder(file: file)
                    Text(InstructionsCopy.readOrderNote(file))
                        .shText(.caption)
                        .foregroundStyle(Color.sh.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                InstructionsUnavailable(model: model, hosts: hosts)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, MobileLayout.settingsPadPageInset)
        .padding(.bottom, MobileLayout.instructionsPadSpacing)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .shAnimation(.content, value: focus.editing)
    }

    /// History and Save, as the bar's glass.
    private func actions(_ model: ClientInstructions, hosts: [SettingsHost], historyAvailable: Bool) -> some View {
        HStack(spacing: SH.Space.m) {
            PadBarButton(title: "History", disabled: !historyAvailable) { showsHistory = true }
                .popover(isPresented: $showsHistory, arrowEdge: .top) {
                    InstructionsHistoryList(entries: model.history(file, in: hosts)) { entry in
                        showsHistory = false
                        Task { await model.restore(entry, in: hosts) }
                    }
                }
            PadBarPrimary(title: "Save to all hosts", disabled: !model.isEdited(file) || model.busy) { Task { await model.save(file, in: hosts) } }
        }
        .fixedSize()
    }

    /// The editor card: the file's path and "● edited" over the file.
    private func editor(_ model: ClientInstructions, hosts: [SettingsHost], path: String) -> some View {
        let sh = Color.sh
        return VStack(spacing: 0) {
            HStack(spacing: SH.Space.m) {
                Text(path)
                    .font(.sh(.mono))
                    .foregroundStyle(sh.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: SH.Space.m)
                if model.isEdited(file) {
                    Text("● edited").font(.sh(.caption)).foregroundStyle(sh.lanternText)
                }
            }
            .padding(.vertical, SH.Space.m)
            .padding(.horizontal, SH.Space.l)
            .background(sh.bgSunken)
            SHHairline()
            InstructionsTextEditor(
                text: Binding(get: { model.text(file, in: hosts) }, set: { model.setText($0, file: file, in: hosts) }),
                saved: model.saved(file, in: hosts) ?? "",
                metrics: .pad, focus: focus, accessibilityLabel: file.fileName
            )
            .frame(minHeight: MobileLayout.instructionsEditorMinHeight, maxHeight: .infinity)
        }
        .background(sh.bgWindow)
        .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
        .shBorder(sh.lineSubtle, radius: SH.Radius.l)
    }
}

/// The shared instruction order or Pi's full sequence, with the open file marked.
private struct InstructionsReadOrder: View {
    let file: InstructionFile

    private var steps: [(title: String, file: InstructionFile?)] {
        switch file {
        case .agents:
            [("Shepherd’s AGENTS.md", .agents), ("Repo root AGENTS.md", nil)]
        case .appendSystem:
            [("Pi system prompt", nil), ("Shepherd’s AGENTS.md", .agents), ("Parent folders", nil),
             ("Repo AGENTS.md", nil), ("APPEND_SYSTEM.md", .appendSystem)]
        }
    }

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.s) {
            Text(file == .agents ? "Shared instruction order" : "Pi reads in this order").shSectionLabel()
            SHWrapStack(spacing: SH.Space.s, lineSpacing: SH.Space.s) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 {
                        Text("→").font(.sh(.caption)).foregroundStyle(sh.textTertiary).accessibilityHidden(true)
                    }
                    chip(step.title, marked: step.file == file)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Read in this order: " + steps.map { $0.title }.joined(separator: ", "))
    }

    private func chip(_ title: String, marked: Bool) -> some View {
        let sh = Color.sh
        return Text(title)
            .font(.sh(.micro, weight: .regular))
            .foregroundStyle(marked ? sh.textPrimary : sh.textSecondary)
            .padding(.vertical, SH.Space.xs)
            .padding(.horizontal, SH.Space.m)
            .background(marked ? sh.lanternTint : .clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .shBorder(marked ? sh.lanternText : sh.lineSubtle, radius: SH.Radius.s)
    }
}

/// History's popover: the open file's saves on the host edited, newest first, each but the
/// current one with Restore.
private struct InstructionsHistoryList: View {
    let entries: [InstructionHistoryEntry]
    let restore: (InstructionHistoryEntry) -> Void

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Text("History").font(.sh(.headline)).foregroundStyle(sh.textPrimary)
            if entries.isEmpty {
                Text("No saves yet. Each save is kept here, to restore.")
                    .shText(.caption).foregroundStyle(sh.textTertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { SHHairline() }
                            row(entry, current: index == 0)
                        }
                    }
                }
            }
        }
        .padding(SH.Space.l)
        .frame(width: MobileLayout.instructionsHistoryWidth)
        .frame(maxHeight: MobileLayout.instructionsHistoryMaxHeight)
        .background(sh.bgRaised)
    }

    private func row(_ entry: InstructionHistoryEntry, current: Bool) -> some View {
        let sh = Color.sh
        let when = InstructionsPresentation.historyDate(entry.savedAt)
        return HStack(spacing: SH.Space.m) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(entry.summary).font(.sh(.ui)).foregroundStyle(sh.textPrimary).lineLimit(2)
                Text(entry.origin.map { "\(when) · from \($0)" } ?? when)
                    .font(.sh(.caption)).foregroundStyle(sh.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if current {
                Text("current").font(.sh(.caption)).foregroundStyle(sh.textTertiary)
            } else {
                Button("Restore") { restore(entry) }.buttonStyle(.settingsPill)
            }
        }
        .padding(.vertical, SH.Space.m)
    }
}

/// The page's words.
private enum InstructionsCopy {
    /// Under the editor's file name on the phone.
    static let scope = "Every host"
    /// Beside History and Save on the iPad.
    static let padNote = "Shared across the fleet. Every Mac gets each save."

    /// Under the read order: why the open file sits where it does.
    static func readOrderNote(_ file: InstructionFile) -> String {
        switch file {
        case .agents:
            "Pi and Kestrel read Shepherd’s AGENTS.md before the repo root’s AGENTS.md. Kestrel reads only these two instruction files."
        case .appendSystem:
            "Only Pi adds APPEND_SYSTEM.md to the end of its system prompt. Keep it short."
        }
    }
}
