import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The loop editor's own sections on iPhone and iPad (LoopEditorPhone; Settings ▸ Experiments ▸ Loops
// on a host that serves `loops.v1`): Start from a built-in, and Run or Goal. A Run loop keeps the
// automation editor's sections; a Goal loop's are summary rows, each pushing its page
// (`LoopEditorPages`).

/// Start from: Blank or a built-in, as chips (a new loop only).
struct LoopTemplateChips: View {
    let chosen: String
    let choose: (LoopTemplate?) -> Void

    var body: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: SH.Space.m) {
                    chip("Blank", on: chosen == "blank") { choose(nil) }
                    ForEach(LoopTemplate.builtIns) { builtIn in
                        chip(builtIn.name, on: chosen == builtIn.id) { choose(builtIn) }
                    }
                }
                .padding(.vertical, SH.Space.xs)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            Text("A built-in fills the loop in for you to review before it saves.")
        }
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.sh(.ui, weight: on ? .medium : .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .padding(.horizontal, SH.Space.l)
                .padding(.vertical, SH.Space.s)
                .background(on ? Color.sh.bgSelected : Color.sh.bgRaised, in: Capsule())
                .overlay { Capsule().strokeBorder(on ? Color.clear : Color.sh.lineStrong, lineWidth: 1) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// Run or Goal, and a Goal loop's goal in words. A saved Goal loop stays one: no request turns it
/// back into a Run loop.
struct LoopKindSection: View {
    @Binding var loop: LoopSpecForm
    let savedGoal: Bool
    let switchToGoal: () -> Void

    var body: some View {
        Section {
            SettingsSegments("Kind", selection: Binding(get: { loop.kind }, set: { kind in
                if kind == .goal, loop.kind != .goal { switchToGoal() }
                loop.kind = kind
            }), options: [(.run, "Run"), (.goal, "Goal")])
                .disabled(savedGoal)
                .listRowInsets(EdgeInsets(top: SH.Space.s, leading: SH.Space.l, bottom: SH.Space.s, trailing: SH.Space.l))
            if loop.kind == .goal {
                TextField("Goal", text: $loop.goal, prompt: Text("p95 checkout latency under 300 ms"), axis: .vertical)
                    .font(.sh(.ui))
                    .lineLimit(1...4)
                    .accessibilityLabel("Goal")
            }
        } footer: {
            Text(loop.kind == .goal
                 ? (savedGoal ? "A goal loop stays one. Delete it and make a run loop instead." : "Each cycle suggests, offers options for you to pick, builds a pull request and learns from it.")
                 : "Each event starts one thread that follows the prompt.")
        }
    }
}
