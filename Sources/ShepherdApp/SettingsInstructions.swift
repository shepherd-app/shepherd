import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Settings ▸ Instructions lists AGENTS.md. Pi opens the same editor for APPEND_SYSTEM.md.
struct InstructionsSettings: View {
    @Bindable var model: InstructionsModel

    var body: some View {
        Group {
            if model.editing { editor } else { list }
        }
        .task { await model.refresh() }
    }

    private var list: some View {
        SettingsPage(title: "Instructions") {
            if let problem = model.local?.historyProblem {
                SHInlineProblem(problem)
            }
            SettingsGroup(title: "Shared across Macs") {
                InstructionFileRow(model: model, file: .agents)
            }
        }
    }

    private var editor: some View {
        SettingsPage(title: model.file.fileName) {
            InstructionsMainColumn(model: model)
        }
    }

}

struct InstructionFileRow: View {
    let model: InstructionsModel
    let file: InstructionFile

    var body: some View {
        SettingsRow(title: file.fileName, subtitle: Self.size(model.text(file))) {
            HStack(spacing: AppLayout.settingsControlsSpacing) {
                SettingsOpenIn(text: Binding(get: { model.text(file) }, set: { model.setText($0, file: file) }), name: file.fileName)
                Button("Edit") {
                    model.file = file
                    model.editing = true
                }
                .buttonStyle(.sh(.secondary, size: .s))
                .accessibilityLabel("Edit \(file.fileName)")
            }
        }
    }

    static func size(_ text: String) -> String {
        let bytes = text.utf8.count
        return bytes == 1 ? "1 byte" : "\(bytes) bytes"
    }
}

// MARK: Files

/// The open file's editor.
struct InstructionsMainColumn: View {
    @Bindable var model: InstructionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            if let copy = model.adoptable(model.file) {
                // Pi already reads this copy from its own home.
                SHNoteCard(glyph: "square.and.arrow.down", link: "Use it here", action: { model.adoptImported(model.file) }) {
                    Text("Import \(copy.name) into this empty file?")
                        .shText(size: SHPiSignInMetrics.noteProseSize, lineHeight: SHPiSignInMetrics.proseLeading)
                        .foregroundStyle(Color.sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .shTransition(.disclosure)
            }
            if let problem = model.local?.historyProblem ?? model.problem {
                SHInlineProblem(problem).shTransition(.disclosure)
            }
            InstructionsEditorCard(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// The open file in the Settings editor card: its name, "● edited", History, Revert and Save, then the editor.
private struct InstructionsEditorCard: View {
    @Bindable var model: InstructionsModel
    @State private var showsHistory = false

    private var file: InstructionFile { model.file }
    private var edited: Bool { model.isEdited(file) }

    var body: some View {
        SettingsEditorCard(name: file.fileName, edited: edited,
                           openIn: Binding(get: { model.text(file) }, set: { model.setText($0, file: file) })) {
            history
            revertAndSave
        } content: {
            content
        }
        .help(model.path(of: file) ?? "")
    }

    /// The open file's saves, each one restorable (a save another Mac made is there too).
    private var history: some View {
        Button("History") { showsHistory.toggle() }
            .buttonStyle(.sh(.ghost, size: .s))
            .disabled(model.local?.historyProblem != nil)
            .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                ScrollView(.vertical) {
                    InstructionsHistoryList(model: model, now: Date())
                        .padding(.horizontal, SH.Space.l)
                        .padding(.vertical, SH.Space.m)
                }
                .scrollIndicators(.hidden)
                .frame(width: AppLayout.instructionsHistoryPopoverWidth)
                .frame(maxHeight: AppLayout.instructionsHistoryPopoverMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color.sh.bgRaised)
            }
    }

    /// Revert and the primary Save; both wait for an edit.
    @ViewBuilder private var revertAndSave: some View {
        Button("Revert") { model.revert() }
            .buttonStyle(.sh(.ghost, size: .s))
            .disabled(!edited || model.busy)
        Button { Task { await model.save() } } label: { Text("Save") }
        .buttonStyle(.sh(.bold, size: .s))
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!model.canSave)
    }

    @ViewBuilder private var content: some View {
        if let saved = model.saved(file) {
            let file = file
            InstructionsEditor(
                text: Binding(get: { model.text(file) }, set: { model.setText($0, file: file) }),
                saved: saved,
                accessibilityLabel: file.fileName
            )
            .id(file)
        } else {
            VStack(spacing: SH.Space.m) {
                Text("Loading…")
                    .font(.sh(.caption))
                    .shShimmer(active: true)
            }
            .padding(SH.Space.xxl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The open file's saves, newest first: the date, what changed, and Restore (the newest is the
/// file as it is, so it reads "current" instead).
private struct InstructionsHistoryList: View {
    var model: InstructionsModel
    let now: Date

    var body: some View {
        let sh = Color.sh
        let entries = model.history()
        VStack(spacing: 0) {
            if entries.isEmpty {
                Text(model.saved(model.file) == nil ? "Not read yet." : "No saves yet.")
                    .font(.shSans(AppLayout.instructionsHistoryTextSize))
                    .foregroundStyle(sh.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: AppLayout.instructionsHistoryRowMinHeight, alignment: .leading)
                    .overlay(alignment: .top) { SHHairline() }
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                HStack(spacing: SH.Space.m + SH.Space.xxs) {
                    Text(InstructionsPresentation.historyDate(entry.savedAt, now: now))
                        .font(.shMono(AppLayout.instructionsHistoryTextSize))
                        .foregroundStyle(sh.textTertiary)
                        .frame(width: AppLayout.instructionsHistoryDateWidth, alignment: .leading)
                    Text(entry.summary)
                        .font(.shSans(AppLayout.instructionsHistoryTextSize))
                        .foregroundStyle(sh.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.summary)
                    Spacer(minLength: SH.Space.m)
                    if index == 0 {
                        Text("current")
                            .font(.shSans(AppLayout.instructionsHistoryTextSize))
                            .foregroundStyle(sh.textTertiary)
                    } else {
                        Button("Restore") { Task { await model.restore(entry) } }
                            .buttonStyle(.shLink(font: .shSans(AppLayout.instructionsHistoryTextSize)))
                            .disabled(model.busy)
                            .accessibilityLabel("Restore the version saved \(InstructionsPresentation.historyDate(entry.savedAt, now: now))")
                    }
                }
                .frame(minHeight: AppLayout.instructionsHistoryRowMinHeight)
                .overlay(alignment: .top) { SHHairline() }
            }
        }
    }
}
