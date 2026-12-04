import SwiftUI
import ShepherdRemote
import ShepherdCore
import ShepherdUI

/// New project (ProjectLead-New): Name (required), Goal (optional) and Spaces (optional), then Cancel and Create project.
/// Measures are `SHLeadMetrics.sheet*`: one side inset and one label gap throughout, and the sheet is as tall as its content. Create sends one `logicalProjects(.create)` to
/// the owner with the chosen Spaces in the same request, so the project and its links commit together or not at all. A failure stays
/// in the sheet with the host's own words and the same ID, so Retry is safe.
struct NewProjectSheet: View {
    var vm: ShepherdViewModel
    /// The draft lives on the view model, so the sheet, the tests and VoiceOver all edit the one value.
    @Binding var draft: NewLogicalProjectDraft
    let dismiss: () -> Void
    @State private var failure: String?
    @State private var choosingFolder = false
    @FocusState private var nameFocused: Bool

    private var spaces: [Space] { vm.linkableLogicalProjectSpaces }
    private var chosen: [Space] { draft.spaces.compactMap { id in spaces.first { $0.id == id } } }
    private var addable: [Space] { spaces.filter { !draft.spaces.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: SHLeadMetrics.sheetGroupGap) {
                field("Name", optional: false) {
                    TextField("e.g. Sample App", text: $draft.name)
                        .textFieldStyle(SHLeadFieldStyle())
                        .focused($nameFocused)
                        .accessibilityLabel("Project name")
                        .onSubmit(create)
                }
                field("Goal", optional: true) {
                    TextField("One line of what you’re trying to get done", text: $draft.goal)
                        .textFieldStyle(SHLeadFieldStyle())
                        .accessibilityLabel("Goal")
                        .onSubmit(create)
                }
                // The help reads as part of the label, so the control keeps the same label-to-field gap as Name and Goal.
                VStack(alignment: .leading, spacing: SHLeadMetrics.sheetLabelGap) {
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        label("Spaces", optional: true)
                        Text("Folders threads work in. Leave it empty and the project adds spaces as the work needs them. You can turn that off in its settings.")
                            .font(.sh(.caption))
                            .lineSpacing(SHLeadMetrics.sheetHelpLineSpacing)
                            .foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: SH.Space.s) {
                        ForEach(chosen) { space in chosenRow(space) }
                        addMenu
                    }
                }
                if let failure {
                    Text(failure).font(.sh(.caption)).foregroundStyle(Color.sh.failed)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .accessibilityLabel("Could not create the project: \(failure)")
                }
            }
            .padding(.horizontal, SHLeadMetrics.sheetSide)
            .padding(.bottom, SHLeadMetrics.sheetSide)
            footer
        }
        // Sized to its content: the sheet grows with chosen spaces or a failure instead of holding a fixed height.
        .frame(width: SHLeadMetrics.sheetWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.sh.bgRaised)
        // A new sheet opens in Name, ready to type. A draft that already has a name keeps no artificial selection of it: the
        // field takes focus when the person clicks it, and an editable control behaves as it does anywhere else.
        .onAppear { if draft.name.isEmpty { nameFocused = true } }
        .shAnimation(.disclosure, value: failure)
        .shAnimation(.disclosure, value: draft.spaces)
        .sheet(isPresented: $choosingFolder) {
            // One owner today: This Mac. The folder becomes a Space here, and the new project links it with its first request.
            ProjectFolderPicker(vm: vm, route: .thisMac, chosen: { space in if !draft.spaces.contains(space) { draft.spaces.append(space) } },
                                close: { choosingFolder = false })
                .dialogSheetFrame()
        }
    }

    // MARK: Parts

    private var header: some View {
        // Title and close share the body's side inset, centred on one line.
        HStack(alignment: .center, spacing: SH.Space.l) {
            Text("New project").font(.sh(.title, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                SHLeadCloseMark()
                    .stroke(Color.sh.textSecondary, style: StrokeStyle(lineWidth: SHLeadMetrics.sheetCloseStroke, lineCap: .round))
                    .frame(width: SHLeadMetrics.sheetCloseGlyph, height: SHLeadMetrics.sheetCloseGlyph)
                    .frame(width: SHLeadMetrics.sheetClose, height: SHLeadMetrics.sheetClose)
                    .overlay(Circle().stroke(Color.sh.lineStrong, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(draft.creating)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, SHLeadMetrics.sheetSide)
        .padding(.top, SHLeadMetrics.sheetHeaderTop)
        .padding(.bottom, SHLeadMetrics.sheetHeaderGap)
    }

    private func label(_ title: String, optional: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.xs) {
            Text(title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
            if optional { Text("optional").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary) }
        }
        .accessibilityElement(children: .combine)
    }

    private func field<Content: View>(_ title: String, optional: Bool, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: SHLeadMetrics.sheetLabelGap) {
            label(title, optional: optional)
            content()
        }
    }

    private func chosenRow(_ space: Space) -> some View {
        HStack(spacing: SH.Space.m) {
            Image(systemName: "folder").font(.system(size: SHLeadMetrics.toolbarGlyph)).foregroundStyle(Color.sh.textSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(space.name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                Text((space.path as NSString).abbreviatingWithTildeInPath).font(.sh(.mono)).foregroundStyle(Color.sh.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: SH.Space.m)
            Button("Remove") { draft.spaces.removeAll { $0 == space.id } }
                .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.ui)))
                .accessibilityLabel("Remove \(space.name)")
        }
    }

    private var addMenu: some View {
        // Drawn as the text fields above (same height, radius, fill and line, full width), so the control reads as the
        // section's field rather than a stray button; the chevrons say it opens a menu.
        Menu {
            ForEach(addable) { space in
                Button(space.name) { draft.spaces.append(space.id) }
            }
            // A fresh profile has no Spaces: the menu still offers a folder (ProjectLead-AddsSpace), registered and added in one step.
            if addable.isEmpty { Button("No spaces to choose from yet") {}.disabled(true) }
            Divider()
            Button(ProjectFolderRoute.thisMac.menuTitle) { choosingFolder = true }
        } label: {
            HStack(spacing: SH.Space.m) {
                Text("Add a space…").font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
                Spacer(minLength: 0)
                SHGlyph.popupChevrons.image
                    .font(.system(size: SHLeadMetrics.sheetPopupChevron, weight: .semibold))
                    .foregroundStyle(Color.sh.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, SHLeadMetrics.sheetFieldPadding)
            .frame(maxWidth: .infinity, minHeight: SHLeadMetrics.sheetFieldHeight, maxHeight: SHLeadMetrics.sheetFieldHeight)
            .background(Color.sh.bgSunken, in: RoundedRectangle(cornerRadius: SHLeadMetrics.sheetFieldRadius))
            .shBorder(Color.sh.lineStrong, radius: SHLeadMetrics.sheetFieldRadius)
            .contentShape(RoundedRectangle(cornerRadius: SHLeadMetrics.sheetFieldRadius))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(draft.creating)
        .accessibilityLabel("Add a space…")
        .help(addable.isEmpty && !spaces.isEmpty ? "Every space is already added. Choose a folder to add another." : "Add a space…")
    }

    private var footer: some View {
        VStack(spacing: 0) {
            SHHairline()
            HStack(spacing: SH.Space.m) {
                Spacer(minLength: 0)
                Button("Cancel", action: dismiss)
                    .buttonStyle(SHLeadSheetButton(.ghost))
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.creating)
                Button(draft.creating ? "Creating…" : "Create project", action: create)
                    .buttonStyle(SHLeadSheetButton(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canCreate)
            }
            .padding(.horizontal, SHLeadMetrics.sheetSide)
            .padding(.vertical, SHLeadMetrics.sheetFooterPadding)
        }
    }

    // MARK: Create

    private func create() {
        guard draft.canCreate else { return }
        draft.creating = true
        failure = nil
        let draft = draft
        Task {
            // One owner today: This Mac. The chosen Spaces are its own.
            let created = await vm.logicalProjects.create(home: .local, id: draft.id, name: draft.name, goal: draft.goal, spaces: draft.spaces)
            self.draft.creating = false
            if let created {
                vm.newLogicalProject = nil
                vm.openLogicalProject(LogicalProjectRef(home: .local, id: created.id))
            } else {
                failure = vm.logicalProjects.failure?.message ?? "The project was not created."
            }
        }
    }
}
