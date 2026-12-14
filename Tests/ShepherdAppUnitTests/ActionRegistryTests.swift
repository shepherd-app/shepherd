import Foundation
import Testing
@testable import ShepherdApp
import ShepherdRemote

/// The Mac side reads the registry (`ActionRegistry` in ShepherdRemote): titles, default chords
/// and scopes come from the one definition, so menus, Settings and the help sheet cannot drift.
@Suite("Action registry (Mac)")
@MainActor
struct MacActionRegistryTests {
    /// Every rebindable action is registered under its stored name, with the chord the registry
    /// spells — including both ⌘ keys and the hold-to-talk key, which ride as stored tokens.
    @Test func everyActionReadsItsChordTitleAndScopeFromTheRegistry() {
        for action in ShortcutAction.allCases {
            guard let definition = ActionRegistry.definition(id: action.rawValue), let spec = definition.mac else {
                Issue.record("\(action) has no registry chord")
                continue
            }
            #expect(action.title == definition.title, "\(action) title")
            #expect(action.scope == definition.scope, "\(action) scope")
            let chord = action.defaultChord
            #expect(chord.key == spec.key && chord.command == spec.command && chord.shift == spec.shift
                    && chord.option == spec.option && chord.control == spec.control, "\(action) chord")
            #expect(chord.display == spec.display, "\(action) display")
        }
    }

    /// Stop All (⌥⌘.) is a valid, distinct, terminal-reaching default, beside Stop (⌘.).
    @Test func stopAllWorkingFollowsTheRegistryChord() {
        let keys = KeybindingsStore(store: Fixture.defaults())
        #expect(ShortcutAction.stopAllWorking.defaultChord == KeyChord(key: ".", command: true, option: true))
        #expect(keys.validate(ShortcutAction.stopAllWorking.defaultChord, for: .stopAllWorking) == nil)
        #expect(ShortcutAction.stopAllWorking.defaultChord.ghosttyChord == "alt+cmd+period")
        #expect(ShortcutAction.stopAllWorking.reachesPastTerminals)
    }

    /// Settings ▸ Keyboard is generated from the registry: the same groups and order as before,
    /// with Stop All under Thread after Stop. Save and the alternate send keep their own rows.
    @Test func settingsGroupsComeFromTheRegistry() {
        let groups = KeyboardSettings.registryGroups
        #expect(groups.map(\.title) == ["Agents", "Navigation", "Thread", "Window", "Terminal", "Browser", "Designs", "Screen capture", "Dictation"])
        let byTitle = Dictionary(uniqueKeysWithValues: groups.map { ($0.title, $0.actions) })
        #expect(byTitle["Agents"] == [.newAgent, .chooseSpace, .newSpace, .newProject, .renameAgent, .nextAgent, .previousAgent, .nextNeedingYou, .previousNeedingYou, .reviewNext, .deleteAgent, .commandPalette, .quitAndStopAgents])
        #expect(byTitle["Thread"] == [.stopAgent, .stopAllWorking, .modelPicker, .cycleThinkingLevel, .previousTurn, .nextTurn, .inspectSubagent])
        #expect(byTitle["Navigation"] == [.quickOpen, .focusComposer, .findInThread])
        #expect(byTitle["Terminal"] == [.newTerminal, .closeTerminal, .nextTerminal, .previousTerminal, .toggleTerminal, .maximizeTerminal])
        #expect(!groups.flatMap(\.actions).contains(.saveProjectFile))
        #expect(!groups.flatMap(\.actions).contains(.alternateSend))
    }
}
