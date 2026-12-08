import SwiftUI
import ShepherdUI
import AppKit
import ShepherdSpeech

// MARK: Keyboard

/// Rebindable shortcuts, grouped as in the menu bar. A row's keycap is a
/// recorder: click, press the new chord, ⎋ cancels. Fixed chords are listed
/// separately and cannot be recorded over.
struct KeyboardSettings: View {
    var vm: ShepherdViewModel
    private var keys: KeybindingsStore { .shared }
    /// The action currently recording, if any — one recorder at a time.
    @State private var recording: ShortcutAction?
    @State private var errorText: String?
    @State private var errorAction: ShortcutAction?

    private static let groups: [(title: String, actions: [ShortcutAction])] = [
        ("Agents", [.newAgent, .chooseSpace, .newSpace, .newProject, .renameAgent, .nextAgent, .previousAgent, .nextNeedingYou, .previousNeedingYou, .reviewNext, .deleteAgent, .commandPalette, .quitAndStopAgents]),
        ("Navigation", [.quickOpen, .focusComposer, .findInThread]),
        ("Thread", [.stopAgent, .modelPicker, .cycleThinkingLevel, .previousTurn, .nextTurn, .inspectSubagent]),
        ("Window", [.toggleSidebar, .toggleRightPane]),
        ("Terminal", [.newTerminal, .closeTerminal, .nextTerminal, .previousTerminal,
                      .toggleTerminal, .maximizeTerminal]),
        ("Browser", [.focusAddressBar, .selectElement, .browserNewTab]),
        ("Designs", [.importDesign, .designJump, .implementInThread, .copyDesignReference, .designJumpBack]),
        // Answered in every app while Settings ▸ Experiments ▸ Screen capture is on.
        ("Screen capture", [.screenCapture]),
    ]

    /// Dictation's hold-to-talk key, while its experiment is on (Settings ▸ Experiments ▸ Dictation).
    private var groups: [(title: String, actions: [ShortcutAction])] {
        Self.groups + (DictationPreferences.shared.settings.enabled ? [("Dictation", [.dictate])] : [])
    }

    var body: some View {
        let groups = groups
        SettingsPage(title: "Keyboard") {
            ForEach(groups, id: \.title) { group in
                SettingsGroup(title: group.title,
                              footnote: group.title == groups.last?.title ? "Click a shortcut to record a new one. Changes apply everywhere at once." : nil,
                              links: group.title == "Agents" ? [SettingsLink("Reset all") {
                                  keys.resetAll()
                                  vm.rebuildSurfaces()
                                  clearError()
                              }] : []) {
                    ForEach(group.actions, id: \.self) { action in
                        shortcutRow(action, title: action.sentenceTitle)
                    }
                }
                if group.title == "Thread" { whileWorking }
            }
        }
        // A rejected chord's reason discloses under its row.
        .shAnimation(.disclosure, value: errorText)
    }

    /// While pi works: the one key that can be rebound, the alternate send that steers now.
    private var whileWorking: some View {
        SettingsGroup(title: "While the agent is working") {
            shortcutRow(.alternateSend, title: "Send and steer now")
        }
    }

    /// A rebindable shortcut: its keycap records a new chord, and a changed one offers Reset.
    private func shortcutRow(_ action: ShortcutAction, title: String) -> some View {
        SettingsRow(title: title, problem: errorAction == action ? errorText : nil) {
            HStack(spacing: SH.Space.xs) {
                if !keys.isDefault(action) {
                    Button {
                        if let error = keys.reset(action) {
                            errorAction = action
                            errorText = "\(action.defaultChord.display): \(error)"
                        } else {
                            vm.rebuildSurfaces()
                            clearError()
                        }
                    } label: {
                        Text("Reset")
                            .frame(minHeight: SH.Height.controlS)
                    }
                    // SettingsKeyboard: Geist 12, 6pt either side, just before the caps.
                    .buttonStyle(.shLink(font: .shSans(AppLayout.shortcutResetSize)))
                    .padding(.horizontal, SH.Space.s)
                    .accessibilityLabel("Reset \(title)")
                    .shTransition(.disclosure)
                }
                ShortcutRecorder(title: title, isRecording: recording == action, chordText: keys.display(action),
                                 acceptsBothCommand: action == .screenCapture, acceptsHoldKey: action == .dictate) {
                    clearError()
                    recording = recording == action ? nil : action
                } onChord: { chord in
                    recording = nil
                    if let error = keys.assign(chord, to: action) {
                        errorAction = action
                        errorText = "\(chord.display): \(error)"
                    } else {
                        clearError()
                        // Custom chords must fall through focused terminals — rebuild
                        // surfaces so ghostty picks up the new unbind list.
                        vm.rebuildSurfaces()
                    }
                }
            }
            // The recorder swaps its keycap for "Press keys…"; a changed chord
            // grows its Reset link. The rest of the row moves along.
            .shComponentAnimation(.hover, value: recording == action)
            .shComponentAnimation(.disclosure, value: keys.isDefault(action))
        }
    }

    private func clearError() {
        errorText = nil
        errorAction = nil
    }
}

/// The clickable keycap. While recording it swallows key events through a
/// local monitor: ⎋ cancels, anything else becomes the proposed chord.
private struct ShortcutRecorder: View {
    let title: String
    let isRecording: Bool
    let chordText: String
    /// Both ⌘ keys pressed together records as a chord (Screen capture's alone).
    var acceptsBothCommand = false
    /// A right-hand modifier pressed and let go alone records as a hold key (Dictation's alone).
    var acceptsHoldKey = false
    let onToggle: () -> Void
    let onChord: (KeyChord) -> Void
    @State private var monitor: Any?
    @State private var flagsMonitor: Any?
    @State private var bothCommand = BothCommandDetector()
    /// The hold key down alone so far, recorded when it is let go with nothing else.
    @State private var holdKey: DictationHoldKey?

    var body: some View {
        Button(action: onToggle) {
            Group {
                if isRecording {
                    Text("Press keys…")
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.running)
                        .padding(.horizontal, SH.Space.m)
                        .frame(minHeight: SH.Height.controlS)
                        .background(Color.sh.runningTint, in: RoundedRectangle(cornerRadius: SH.Radius.xs))
                        .shBorder(Color.sh.running, radius: SH.Radius.xs)
                } else {
                    SHKeycap(keys: ChordCaps.keys(chordText))
                }
            }
            .frame(minHeight: SH.Height.controlS)
            .contentShape(Rectangle())
            .shFocusRing(radius: SH.Radius.xs)
        }
        .buttonStyle(.plain)
        .help(isRecording ? (acceptsHoldKey ? "Press and let go of the key to hold — ⎋ cancels" : "Press the new shortcut — ⎋ cancels")
              : "Click, then press the new shortcut")
        .accessibilityLabel("\(title) shortcut")
        .accessibilityValue(isRecording ? "Recording" : chordText)
        .accessibilityHint(isRecording ? "Press the new shortcut, or Escape to cancel" : "Records a new shortcut")
        .onChange(of: isRecording, initial: true) { _, now in
            now ? startMonitor() : stopMonitor()
        }
        .onDisappear { stopMonitor() }
    }

    private func startMonitor() {
        guard monitor == nil else { return }
        KeybindingsStore.shared.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                if event.keyCode == 53 { // ⎋
                    onToggle()
                } else if let chord = KeyChord(event: event) {
                    onChord(chord)
                } else {
                    NSSound.beep()
                }
            }
            return nil // recording swallows the event either way
        }
        if acceptsHoldKey {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                MainActor.assumeIsolated {
                    let flags = UInt64(event.modifierFlags.rawValue)
                    if let alone = DictationHoldKey.alone(deviceFlags: flags) {
                        holdKey = alone
                    } else if flags & DictationHoldKey.allModifierFlags == 0, let key = holdKey {
                        holdKey = nil
                        onChord(KeyChord(holdKey: key))
                    } else {
                        holdKey = nil
                    }
                }
                return event
            }
        }
        if acceptsBothCommand {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                MainActor.assumeIsolated {
                    if bothCommand.update(flags: UInt64(event.modifierFlags.rawValue), at: event.timestamp) { onChord(.bothCommand) }
                }
                return event
            }
        }
    }

    private func stopMonitor() {
        KeybindingsStore.shared.isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        bothCommand = BothCommandDetector()
        holdKey = nil
    }
}
