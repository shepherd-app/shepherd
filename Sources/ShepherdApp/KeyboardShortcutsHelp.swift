import SwiftUI
import ShepherdRemote
import ShepherdUI

/// Help ▸ Keyboard Shortcuts (⇧⌘/): every command in the registry (`ActionRegistry`), grouped
/// as Settings ▸ Keyboard groups it, which is where a chord is rebound. Generated from the
/// registry so the sheet, the menus and the palettes cannot drift apart; a rebound Mac chord
/// shows its current keys here.
struct KeyboardShortcutsHelp: View {
    var vm: ShepherdViewModel
    private var keys: KeybindingsStore { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: SH.Space.xs) {
                    Text("Keyboard Shortcuts")
                        .font(.sh(.title))
                        .foregroundStyle(Color.sh.textPrimary)
                    Text("Rebind any shortcut in Settings ▸ Keyboard.")
                        .shText(.caption)
                }
                Spacer()
                Button("Done") { vm.showKeyboardShortcutsHelp = false }
                    .buttonStyle(.sh(.secondary))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(SH.Space.l)

            ScrollView {
                VStack(alignment: .leading, spacing: SH.Space.xl) {
                    ForEach(ActionRegistry.helpGroups(platform: [.macOS], display: display), id: \.group) { section in
                        VStack(alignment: .leading, spacing: SH.Space.s) {
                            Text(section.group.title)
                                .shText(.caption)
                                .textCase(.uppercase)
                            ForEach(section.rows, id: \.id) { row in
                                HStack(spacing: SH.Space.m) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(row.title)
                                            .font(.sh(.ui))
                                            .foregroundStyle(Color.sh.textPrimary)
                                        if let availability = row.availability {
                                            Text(availability)
                                                .shText(.caption)
                                        }
                                    }
                                    Spacer()
                                    if let display = row.display {
                                        SHKeycap(keys: ChordCaps.keys(display))
                                    }
                                }
                                .padding(.vertical, SH.Space.xs)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(row.title)
                                .accessibilityValue(row.display ?? "")
                            }
                        }
                    }
                }
                .padding(.horizontal, SH.Space.l)
                .padding(.bottom, SH.Space.l)
            }
        }
        .frame(width: 560, height: 640)
    }

    /// A definition's current Mac keys: its rebound chord when the store has one, else the
    /// registry default (or a fixed family's spelling).
    private func display(_ definition: ActionDefinition) -> String? {
        if let action = ShortcutAction(rawValue: definition.id) {
            return keys.display(action)
        }
        return definition.display(for: [.macOS])
    }
}
