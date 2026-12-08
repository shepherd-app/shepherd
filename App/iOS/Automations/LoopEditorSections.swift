import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The loop editor's own sections on iPhone and iPad (LoopEditorPhone; Settings ▸ Experiments ▸ Loops
// on a host that serves `loops.v1`): Start from a built-in, Run or Goal and the goal, then for a Goal
// loop how it measures and how its cycles run. The trigger, folder and pins are the automation
// editor's own sections, after these. Each part is its own section, so later fields (a step's model,
// its sources and servers, what it may write) go in beside them.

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

/// Measure: the metric and its source, the target and which way is better, how often it's read,
/// and when the goal counts as done.
struct LoopMeasureSection: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
            Picker("Metric", selection: Binding(get: { loop.metricKind }, set: { loop.setMetricKind($0) })) {
                // An MCP tool's metric isn't offered yet; one a loop already reads shows as itself.
                ForEach(LoopSpecForm.MetricKind.allCases + (loop.metricKind == .mcp ? [.mcp] : []), id: \.self) { Text($0.title).tag($0) }
            }
            if loop.metricKind == .mcp {
                Text(loop.metricText).font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
            } else if loop.metricKind != .none {
                TextField(sourcePrompt, text: $loop.metricText, prompt: Text(sourcePrompt))
                    .font(loop.metricKind == .command || loop.metricKind == .ci ? .sh(.mono) : .sh(.ui))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel(sourcePrompt)
            }
            if loop.metricKind != .none {
                HStack(spacing: SH.Space.m) {
                    Text("Target").font(.sh(.ui))
                    Spacer(minLength: SH.Space.m)
                    TextField("Target", text: $loop.target, prompt: Text("300"))
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: MobileLayout.loopTargetWidth)
                        .accessibilityLabel("Target")
                    TextField("Unit", text: $loop.unit, prompt: Text("ms"))
                        .textInputAutocapitalization(.never)
                        .frame(maxWidth: MobileLayout.loopUnitWidth)
                        .accessibilityLabel("Unit")
                }
                Picker("Better", selection: $loop.better) {
                    Text("Lower is better").tag(LoopMetricSpec.Direction.lower)
                    Text("Higher is better").tag(LoopMetricSpec.Direction.higher)
                }
                Picker("Read", selection: $loop.intervalSeconds) {
                    ForEach(LoopSpecForm.intervals, id: \.self) { Text(LoopWords.interval($0).prefix(1).uppercased() + LoopWords.interval($0).dropFirst()).tag($0) }
                }
            }
            Picker("Done when", selection: $loop.done) {
                ForEach(LoopSpecForm.DoneKind.allCases.filter { $0 != .metric || loop.metricKind != .none }, id: \.self) {
                    Text($0 == .metric ? "Meets target" : $0.title).tag($0)
                }
            }
            if loop.done == .command {
                TextField("Done command", text: $loop.doneCommand, prompt: Text("swift test"))
                    .font(.sh(.mono))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Picker("Then", selection: $loop.afterDone) {
                if loop.metricKind != .none { Text("Keep watching").tag(LoopAfterDone.keepWatching) }
                Text("Stop").tag(LoopAfterDone.stop)
            }
        } header: {
            Text("Measure")
        } footer: {
            if loop.metricKind != .none {
                Text("Reading the metric never involves a model. Its output is read for a number, as data.")
            }
        }
    }

    private var sourcePrompt: String {
        switch loop.metricKind {
        case .command: "scripts/bench-checkout.sh --p95"
        case .ci: "ci.yml"
        case .githubCount: "is:issue is:open label:bug"
        case .agent: "What Reflect reads, and where"
        case .none, .mcp: ""
        }
    }
}

/// Run: the slip and continue triggers, the Pick checkpoint, what it explores, its limits and where
/// its steps run. The schedule and GitHub triggers are the Trigger section's.
struct LoopRunSection: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
            if loop.metricKind != .none {
                Toggle(isOn: $loop.onSlip) { Text(loop.slipWords).font(.sh(.ui)) }
            }
            Toggle(isOn: $loop.continues) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text("Continue").font(.sh(.ui))
                    Text("Start the next cycle when one ends, until done or the daily cap").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                }
            }
            Picker("Pick", selection: $loop.pick) {
                Text("Ask me").tag(LoopPickMode.ask)
                Text("Build the recommended").tag(LoopPickMode.recommended)
            }
            Picker("Explore", selection: $loop.explore) {
                Text("The top suggestion").tag(LoopExplore.top)
                Text("Every suggestion").tag(LoopExplore.all)
            }
            Stepper(value: $loop.budget.cyclesPerDay, in: 0...24) {
                LabeledContent("Cycles a day", value: loop.budget.cyclesPerDay == 0 ? "No cap" : "\(loop.budget.cyclesPerDay)").font(.sh(.ui))
            }
            Stepper(value: $loop.budget.openPRs, in: 1...5) {
                LabeledContent("Open PRs", value: "\(loop.budget.openPRs)").font(.sh(.ui))
            }
            Picker("Runs on", selection: Binding(get: { loop.placement == .auto ? 1 : 0 },
                                                  set: { loop.placement = $0 == 1 ? .auto : .thisMac })) {
                Text("Its host").tag(0)
                Text("Auto across the Fleet").tag(1)
            }
        } header: {
            Text("Run")
        } footer: {
            Text("Pull requests are always left for your review. A loop never merges.")
        }
    }
}
