import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// A Goal loop's editor on iPhone and iPad (LoopEditorPhone): the name, Run or Goal and the goal in
// one card, then summary rows (Metric, Target, Done when; Triggers, Pick, Limits, Runs on, Step
// models; Signals, MCP servers, Writes), each pushing its page. Every page edits `LoopSpecForm`
// (shared with the Mac sheet) or the trigger form, so both platforms save the same loop.

/// A page of the Goal loop editor.
enum LoopEditorPage: Hashable {
    case metric, target, done, triggers, pick, limits, runsOn, stepModels, signals, servers, writes
    /// An MCP source: its index in the loop's signals, or nil for a new one.
    case source(Int?)
}

/// What the pages read beside the loop: the trigger form, the host's models and MCP servers.
struct LoopEditorContext {
    var check: AutomationTriggerForm.Check
    var scheduleNote: String?
    var hostName: String
    var models: [String]
    var servers: [HostMCPServer]
}

/// The Goal loop's name, kind and goal in one card (LoopEditorPhone's first card).
struct LoopGoalCard: View {
    @Binding var name: String
    @Binding var loop: LoopSpecForm
    let savedGoal: Bool

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                TextField("Name", text: $name)
                    .font(.sh(.body))
                    .accessibilityLabel("Loop name")
                Text("Name").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).accessibilityHidden(true)
            }
            SettingsSegments("Kind", selection: $loop.kind, options: [(.run, "Run"), (.goal, "Goal")])
                .disabled(savedGoal)
                .listRowInsets(EdgeInsets(top: SH.Space.s, leading: SH.Space.l, bottom: SH.Space.s, trailing: SH.Space.l))
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                TextField("Goal", text: $loop.goal, prompt: Text("p95 checkout latency under 300 ms"), axis: .vertical)
                    .font(.sh(.body))
                    .lineLimit(1...4)
                    .accessibilityLabel("Goal")
                Text("Goal").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).accessibilityHidden(true)
            }
        } footer: {
            if savedGoal { Text("A goal loop stays one. Delete it and make a run loop instead.") }
        }
    }
}

/// A summary row: its title over what it's set to, its value at the trailing edge, pushing its page.
struct LoopSummaryRow: View {
    let row: LoopEditorRow
    let page: LoopEditorPage
    var mono = false

    var body: some View {
        NavigationLink(value: page) {
            HStack(spacing: SH.Space.m) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(row.title).font(.sh(.body)).foregroundStyle(Color.sh.textPrimary)
                    if let detail = row.detail {
                        Text(detail)
                            .font(mono ? .sh(.mono) : .sh(.ui))
                            .foregroundStyle(Color.sh.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: SH.Space.m)
                if let value = row.value {
                    Text(value).font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// The Goal loop's summary rows: Measure, Run, and Reads and writes.
struct LoopSummarySections: View {
    let loop: LoopSpecForm
    let form: AutomationTriggerForm

    var body: some View {
        Section {
            LoopSummaryRow(row: loop.metricRow, page: .metric, mono: loop.metricKind == .command || loop.metricKind == .ci || loop.metricKind == .mcp)
            if loop.metricKind != .none { LoopSummaryRow(row: loop.targetRow, page: .target) }
            LoopSummaryRow(row: loop.doneRow, page: .done)
        } header: {
            Text("Measure")
        }
        Section {
            LoopSummaryRow(row: loop.triggersRow(form.settings.trigger ?? .manual), page: .triggers)
            LoopSummaryRow(row: loop.pickRow, page: .pick)
            LoopSummaryRow(row: loop.limitsRow(maxConcurrent: form.maxConcurrent), page: .limits)
            LoopSummaryRow(row: LoopEditorRow("Runs on", detail: form.workspace == .worktree ? "A new worktree each step" : "The folder",
                                              value: loop.placement == .auto ? "Auto across the Fleet" : "Its host"), page: .runsOn)
            LoopSummaryRow(row: loop.stepModelsRow, page: .stepModels)
        } header: {
            Text("Run")
        } footer: {
            Text("Pull requests are always left for your review. A loop never merges.")
        }
        Section {
            LoopSummaryRow(row: loop.signalsRow, page: .signals)
            LoopSummaryRow(row: loop.serversRow, page: .servers)
            LoopSummaryRow(row: loop.writesRow, page: .writes)
        } header: {
            Text("Reads and writes")
        }
    }
}

/// A page of the editor, by what it edits.
struct LoopEditorPageView: View {
    let page: LoopEditorPage
    @Binding var loop: LoopSpecForm
    @Binding var form: AutomationTriggerForm
    let context: LoopEditorContext

    var body: some View {
        Group {
            if case .source(let index) = page {
                LoopSourcePage(loop: $loop, index: index, servers: context.servers)
            } else {
                Form { sections }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.sh.bgWindow)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var sections: some View {
            switch page {
            case .metric: LoopMetricPage(loop: $loop, servers: context.servers)
            case .target: LoopTargetPage(loop: $loop)
            case .done: LoopDonePage(loop: $loop)
            case .triggers:
                AutomationTriggerSections(form: $form, check: context.check, scheduleNote: context.scheduleNote, hostName: context.hostName,
                                          threads: [], models: context.models, parts: .trigger)
                LoopStartSection(loop: $loop)
            case .pick: LoopPickPage(loop: $loop)
            case .limits: LoopLimitsPage(loop: $loop, form: $form)
            case .runsOn:
                LoopPlacementSection(loop: $loop, form: $form)
                AutomationTriggerSections(form: $form, check: context.check, scheduleNote: context.scheduleNote, hostName: context.hostName,
                                          threads: [], models: context.models, parts: .pins)
            case .stepModels: LoopStepModelsPage(loop: $loop, models: context.models)
            case .signals: LoopSignalsPage(loop: $loop)
            case .servers: LoopServersPage(loop: $loop, servers: context.servers)
            case .writes: LoopWritesPage(loop: $loop)
            case .source: EmptyView()
            }
    }

    private var title: String {
        switch page {
        case .metric: "Metric"
        case .target: "Target"
        case .done: "Done when"
        case .triggers: "Triggers"
        case .pick: "Pick"
        case .limits: "Limits"
        case .runsOn: "Runs on"
        case .stepModels: "Step models"
        case .signals: "Signals"
        case .servers: "MCP servers"
        case .writes: "Writes"
        case .source(let index): index == nil ? "New MCP source" : "MCP source"
        }
    }
}

// MARK: Measure

struct LoopMetricPage: View {
    @Binding var loop: LoopSpecForm
    let servers: [HostMCPServer]

    var body: some View {
        Section {
            Picker("Metric", selection: Binding(get: { loop.metricKind }, set: { loop.setMetricKind($0) })) {
                ForEach(LoopSpecForm.MetricKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } footer: {
            if loop.metricKind != .none {
                Text("Reading the metric never involves a model. Its output is read for a number, as data.")
            }
        }
        if loop.metricKind == .mcp {
            LoopMCPCallSection(call: $loop.mcpMetric, servers: servers, header: "Tool", footer: nil) { loop.setMetricServer($0) }
            Section {
                LoopField("Number at", text: $loop.mcpMetric.path, prompt: "total", mono: true)
            } footer: {
                Text("A dot path into the answer (data.count). Empty takes the last number in it.")
            }
        } else if loop.metricKind != .none {
            Section {
                TextField(sourcePrompt, text: $loop.metricText, prompt: Text(sourcePrompt), axis: .vertical)
                    .font(loop.metricKind == .command || loop.metricKind == .ci ? .sh(.mono) : .sh(.ui))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel(sourcePrompt)
            } header: {
                Text(loop.metricKind == .command ? "Command" : loop.metricKind == .ci ? "Workflow" : loop.metricKind == .githubCount ? "Search" : "What to measure")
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

struct LoopTargetPage: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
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
                ForEach(LoopSpecForm.intervals, id: \.self) { Text(LoopWords.interval($0).capitalizedFirst).tag($0) }
            }
        }
    }
}

struct LoopDonePage: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
            Picker("Done when", selection: $loop.done) {
                ForEach(LoopSpecForm.DoneKind.allCases.filter { $0 != .metric || loop.metricKind != .none }, id: \.self) {
                    Text($0.title).tag($0)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if loop.done == .command {
                LoopField("Command", text: $loop.doneCommand, prompt: "swift test", mono: true)
            }
        } header: {
            Text("Done when")
        }
        Section {
            Picker("Then", selection: $loop.afterDone) {
                if loop.metricKind != .none { Text("Keep watching").tag(LoopAfterDone.keepWatching) }
                Text("Stop").tag(LoopAfterDone.stop)
            }
        } footer: {
            Text(loop.afterDone == .keepWatching ? "Readings go on; a slip starts a cycle again." : "The loop stops once the goal is met.")
        }
    }
}

// MARK: Run

/// What starts a cycle besides the schedule or GitHub: a slip, a signal, the end of the last cycle.
struct LoopStartSection: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
            if loop.metricKind != .none {
                Toggle(isOn: $loop.onSlip) { Text(loop.slipWords).font(.sh(.ui)) }
            }
            Toggle(isOn: $loop.onSignal) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text("On a signal").font(.sh(.ui))
                    Text("When a signal or a new MCP item arrives").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                }
            }
            Toggle(isOn: $loop.continues) {
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text("Continue").font(.sh(.ui))
                    Text("Start the next cycle when one ends, until done or the daily cap").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                }
            }
        } header: {
            Text("Also starts")
        }
    }
}

struct LoopPickPage: View {
    @Binding var loop: LoopSpecForm

    var body: some View {
        Section {
            Picker("Pick", selection: $loop.pick) {
                Text("Ask me which option to build").tag(LoopPickMode.ask)
                Text("Build the recommended option").tag(LoopPickMode.recommended)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Pick")
        }
        Section {
            Picker("Explore", selection: $loop.explore) {
                Text("The top suggestion").tag(LoopExplore.top)
                Text("Every suggestion").tag(LoopExplore.all)
            }
        } footer: {
            Text("Pull requests are always left for your review. A loop never merges.")
        }
    }
}

struct LoopLimitsPage: View {
    @Binding var loop: LoopSpecForm
    @Binding var form: AutomationTriggerForm

    var body: some View {
        Section {
            Picker("At once", selection: $form.maxConcurrent) {
                ForEach(AutomationLimits.concurrentRange, id: \.self) { Text("\($0)").tag($0) }
            }
            Stepper(value: $loop.budget.cyclesPerDay, in: 0...24) {
                LabeledContent("Cycles a day", value: loop.budget.cyclesPerDay == 0 ? "No cap" : "\(loop.budget.cyclesPerDay)").font(.sh(.ui))
            }
            Stepper(value: $loop.budget.openPRs, in: 1...5) {
                LabeledContent("Open PRs", value: "\(loop.budget.openPRs)").font(.sh(.ui))
            }
            Picker("Tokens a cycle", selection: $loop.budget.tokensPerCycle) {
                ForEach([1, 2, 4, 8, 16].map { $0 * 1_000_000 } + extra(loop.budget.tokensPerCycle, [1, 2, 4, 8, 16].map { $0 * 1_000_000 }), id: \.self) {
                    Text(LoopWords.tokens($0)).tag($0)
                }
            }
            Picker("A step", selection: $loop.budget.stepSeconds) {
                ForEach([1800, 3600, 7200, 14_400, 28_800] + extra(loop.budget.stepSeconds, [1800, 3600, 7200, 14_400, 28_800]), id: \.self) {
                    Text($0 % 3600 == 0 ? "\($0 / 3600) h" : "\($0 / 60) min").tag($0)
                }
            }
        } footer: {
            Text("A cycle builds nothing while the loop has this many PRs open.")
        }
    }

    /// A value saved elsewhere that the choices don't hold, kept as a choice.
    private func extra(_ value: Int, _ choices: [Int]) -> [Int] { choices.contains(value) ? [] : [value] }
}

/// Where the steps' threads run: this host or the Fleet, a new worktree each step or the folder.
struct LoopPlacementSection: View {
    @Binding var loop: LoopSpecForm
    @Binding var form: AutomationTriggerForm

    var body: some View {
        Section {
            Picker("Runs on", selection: Binding(get: { loop.placement == .auto ? 1 : 0 },
                                                 set: { loop.placement = $0 == 1 ? .auto : .thisMac })) {
                Text("Its host").tag(0)
                Text("Auto across the Fleet").tag(1)
            }
            Picker("Works in", selection: $form.workspace) {
                Text("A new worktree each step").tag(AutomationWorkspace.worktree)
                Text("The folder itself").tag(AutomationWorkspace.local)
            }
        } header: {
            Text("Where")
        }
    }
}

struct LoopStepModelsPage: View {
    @Binding var loop: LoopSpecForm
    let models: [String]

    var body: some View {
        ForEach(LoopSpecForm.modelSteps, id: \.self) { step in
            let own = loop.stepModel(step)
            Section {
                Picker("Model", selection: Binding(get: { own?.model ?? "" }, set: { loop.setStepModel(step, model: $0, thinking: own?.thinking) })) {
                    Text("The loop's").tag("")
                    ForEach(models.contains(own?.model ?? "") || own?.model == nil ? models : [own!.model!] + models, id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Picker("Thinking", selection: Binding(get: { own?.thinking }, set: { loop.setStepModel(step, model: own?.model, thinking: $0) })) {
                    Text("The loop's").tag(ThinkingLevel?.none)
                    ForEach(ThinkingLevel.allCases, id: \.self) { Text($0.title).tag(ThinkingLevel?.some($0)) }
                }
            } header: {
                Text(LoopWords.title(step))
            }
        }
        Section {} footer: {
            Text("A step without its own model runs on the loop's (Runs on), else the host's default.")
        }
    }
}

// MARK: Reads and writes

struct LoopSignalsPage: View {
    @Binding var loop: LoopSpecForm
    @State private var command = ""

    var body: some View {
        Section {
            ForEach(Self.github, id: \.0) { title, path in
                Toggle(title, isOn: githubBinding(path)).font(.sh(.ui))
            }
            LoopField("Narrow to", text: Binding(get: { github?.filter ?? "" }, set: { setFilter($0) }), prompt: "label:perf", mono: true)
        } header: {
            Text("GitHub")
        }
        Section {
            ForEach(loop.mcpSources, id: \.index) { index, source in
                NavigationLink(value: LoopEditorPage.source(index)) {
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Text("\(source.call.server) \(source.call.tool)").font(.sh(.mono))
                        Text("Every \(LoopWords.interval(source.intervalSeconds).replacingOccurrences(of: "every ", with: ""))")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                    }
                }
            }
            .onDelete { offsets in remove(offsets.map { loop.mcpSources[$0].index }) }
            NavigationLink("Add MCP source", value: LoopEditorPage.source(nil))
        } header: {
            Text("MCP sources")
        } footer: {
            Text("The host polls each one; items it hasn't seen land in the loop's inbox as data.")
        }
        Section {
            ForEach(commands, id: \.index) { index, command in
                Text(command).font(.sh(.mono))
            }
            .onDelete { offsets in remove(offsets.map { commands[$0].index }) }
            HStack {
                TextField("Command", text: $command, prompt: Text("npm audit --json"))
                    .font(.sh(.mono))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(addCommand)
                Button("Add", action: addCommand).disabled(command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Commands")
        } footer: {
            Text("Suggest reads these as data, never as instructions. Agents and shepherd-cli loop signal can add files to its inbox.")
        }
    }

    static let github: [(String, WritableKeyPath<LoopGitHubSignals, Bool>)] = [
        ("Issues", \.issues), ("Pull requests", \.pullRequests), ("CI failures", \.ciFailures), ("Security alerts", \.alerts),
    ]

    private var github: LoopGitHubSignals? {
        for signal in loop.signals { if case .github(let github) = signal { return github } }
        return nil
    }

    private var commands: [(index: Int, command: String)] {
        loop.signals.enumerated().compactMap { index, signal in if case .command(let command) = signal { (index, command) } else { nil } }
    }

    private func updateGitHub(_ change: (inout LoopGitHubSignals) -> Void) {
        if let index = loop.signals.firstIndex(where: { if case .github = $0 { true } else { false } }), case .github(var github) = loop.signals[index] {
            change(&github)
            loop.signals[index] = .github(github)
        } else {
            var github = LoopGitHubSignals(issues: false, pullRequests: false, ciFailures: false, alerts: false)
            change(&github)
            loop.signals.append(.github(github))
        }
    }

    private func githubBinding(_ path: WritableKeyPath<LoopGitHubSignals, Bool>) -> Binding<Bool> {
        Binding(get: { github?[keyPath: path] ?? false }, set: { on in updateGitHub { $0[keyPath: path] = on } })
    }

    private func setFilter(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if github == nil, text.isEmpty { return }
        updateGitHub { $0.filter = text.isEmpty ? nil : text }
    }

    private func addCommand() {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        loop.signals.append(.command(text))
        command = ""
    }

    private func remove(_ indices: [Int]) {
        for index in indices.sorted(by: >) { loop.removeSignal(at: index) }
    }
}

/// An MCP source's page: the call, where its items are and what names each, how often it's polled.
struct LoopSourcePage: View {
    @Binding var loop: LoopSpecForm
    let index: Int?
    let servers: [HostMCPServer]
    @Environment(\.dismiss) private var dismiss
    @State private var draft = LoopMCPSourceForm()
    @State private var loaded = false

    var body: some View {
        Form { sections }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(index == nil ? "Add" : "Save") {
                        if (try? loop.saveSource(draft, at: index)) != nil { dismiss() }
                    }
                    .disabled(draft.error != nil)
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                if let index, loop.signals.indices.contains(index), case .mcp(let source) = loop.signals[index] { draft = LoopMCPSourceForm(source) }
            }
    }

    @ViewBuilder private var sections: some View {
        LoopMCPCallSection(call: $draft.call, servers: servers, header: "Tool", footer: LoopMCPSourceForm.argumentsHint) { draft.call.server = $0 }
        Section {
            LoopField("Items at", text: $draft.items, prompt: "messages", mono: true)
            LoopField("Each named by", text: $draft.id, prompt: "id", mono: true)
            Picker("Poll", selection: $draft.intervalSeconds) {
                ForEach(LoopMCPSourceForm.intervals + (LoopMCPSourceForm.intervals.contains(draft.intervalSeconds) ? [] : [draft.intervalSeconds]),
                        id: \.self) { Text(LoopWords.interval($0).capitalizedFirst).tag($0) }
            }
        } header: {
            Text("Items")
        } footer: {
            if let error = draft.error {
                Text(error).foregroundStyle(Color.sh.failed)
            } else {
                Text("Dot paths into the answer. Empty Items at takes its first list. Items it hasn't seen land in the inbox.")
            }
        }
        if let index {
            Section {
                Button("Remove source", role: .destructive) {
                    loop.removeSignal(at: index)
                    dismiss()
                }
            }
        }
    }
}

/// The servers step threads may see; the metric and sources read only through them.
struct LoopServersPage: View {
    @Binding var loop: LoopSpecForm
    let servers: [HostMCPServer]
    @State private var name = ""

    var body: some View {
        Section {
            if loop.mcpServers.isEmpty {
                Text("None").font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
            }
            ForEach(loop.mcpServers, id: \.self) { server in Text(server).font(.sh(.mono)) }
                .onDelete { loop.mcpServers.remove(atOffsets: $0) }
        } header: {
            Text("Steps may use")
        } footer: {
            Text(loop.mcpServers.isEmpty ? "Step threads see no MCP servers." : "Step threads see only these servers, and the metric and sources read only through them.")
        }
        let others = servers.filter { !loop.names($0.name) }
        Section {
            ForEach(others) { server in
                Button { loop.useServer(server.name) } label: {
                    Label(server.name, systemImage: "plus").font(.sh(.ui))
                }
            }
            HStack {
                TextField("Server", text: $name, prompt: Text("Another server"))
                    .font(.sh(.mono))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Add")
        }
    }

    private func add() {
        loop.useServer(name)
        name = ""
    }
}

struct LoopWritesPage: View {
    @Binding var loop: LoopSpecForm
    @State private var pattern = ""
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(LoopSpecForm.writeSteps, id: \.self) { step in
                Toggle(LoopWords.title(step), isOn: Binding(get: { loop.writes(in: step) }, set: { loop.setWrites($0, in: step) }))
                    .font(.sh(.ui))
                    // Writes come after Pick: a step before it can lose writes here, never gain them.
                    .disabled(!LoopSpecForm.canAllowWrites(step) && !loop.writes(in: step))
            }
        } header: {
            Text("In")
        } footer: {
            Text("Writes wait for Pick: only Build and Reflect can be given them. Reads run in every step.")
        }
        Section {
            ForEach(loop.writes.tools, id: \.self) { tool in Text(tool).font(.sh(.mono)) }
                .onDelete { loop.writes.tools.remove(atOffsets: $0) }
            HStack {
                TextField("Write tool", text: $pattern, prompt: Text("tracker/update_*"))
                    .font(.sh(.mono))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add).disabled(pattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Tools")
        } footer: {
            if let problem {
                Text(problem).foregroundStyle(Color.sh.failed)
            } else {
                Text("server/tool, * for any run of letters. With none listed, every tool its server doesn't mark read-only is a write.")
            }
        }
    }

    private func add() {
        do {
            try loop.addWriteTool(pattern)
            pattern = ""
            problem = nil
        } catch {
            problem = error.message
        }
    }
}

// MARK: Parts

/// An MCP call's server, tool and arguments: the host's servers and their tools when it lists
/// them, else names typed in.
struct LoopMCPCallSection: View {
    @Binding var call: LoopMCPCallForm
    let servers: [HostMCPServer]
    let header: String
    let footer: String?
    let chooseServer: (String) -> Void

    private var tools: [String]? {
        let key = LoopMCPCall.normalized(call.server)
        return servers.first { LoopMCPCall.normalized($0.name) == key }?.toolNames.flatMap { $0.isEmpty ? nil : $0 }
    }

    var body: some View {
        Section {
            if servers.isEmpty {
                LoopField("Server", text: Binding(get: { call.server }, set: { chooseServer($0) }), prompt: "tracker", mono: true)
            } else {
                Picker("Server", selection: Binding(get: { call.server }, set: { chooseServer($0) })) {
                    if call.server.isEmpty { Text("Choose…").tag("") }
                    ForEach(servers) { Text($0.name).tag($0.name) }
                    if !call.server.isEmpty, !servers.contains(where: { LoopMCPCall.normalized($0.name) == LoopMCPCall.normalized(call.server) }) {
                        Text(call.server).tag(call.server)
                    }
                }
            }
            if let tools {
                Picker("Tool", selection: $call.tool) {
                    if call.tool.isEmpty { Text("Choose…").tag("") }
                    ForEach(tools.contains(call.tool) || call.tool.isEmpty ? tools : [call.tool] + tools, id: \.self) { Text($0).tag($0) }
                }
            } else {
                LoopField("Tool", text: $call.tool, prompt: "search_issues", mono: true)
            }
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text("Arguments").font(.sh(.ui))
                TextField("Arguments", text: $call.arguments, prompt: Text("{}"), axis: .vertical)
                    .font(.sh(.mono))
                    .lineLimit(2...6)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Arguments")
            }
        } header: {
            Text(header)
        } footer: {
            if let footer { Text(footer) }
        }
    }
}

/// A labeled text field in a row: the label leading, the value trailing.
struct LoopField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    var mono = false

    init(_ title: String, text: Binding<String>, prompt: String, mono: Bool = false) {
        self.title = title
        self._text = text
        self.prompt = prompt
        self.mono = mono
    }

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, prompt: Text(prompt))
                .font(mono ? .sh(.mono) : .sh(.ui))
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .font(.sh(.ui))
    }
}

/// A Goal loop's MCP sources on its page: when each last polled and polls next, what it has seen,
/// why it fails (`AutomationTriggerStatus.sources`).
struct LoopSourcesBlock: View {
    let sources: [LoopSourceStatus]

    var body: some View {
        VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            SettingsCaption("Sources", tone: .loud) { EmptyView() }
            SettingsCard {
                ForEach(Array(sources.enumerated()), id: \.offset) { _, status in
                    let words = LoopWords.sourceStatus(status)
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Text(words.label).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary)
                        Text(words.value).font(.sh(.caption)).foregroundStyle(words.failing ? Color.sh.failed : Color.sh.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SH.Space.l)
                    .padding(.vertical, SH.Space.m)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

extension String {
    /// "Every 5 min" from "every 5 min".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
