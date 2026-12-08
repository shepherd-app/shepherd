import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// What the automation editor opens on.
enum AutomationEditorTarget: Identifiable, Equatable {
    case new
    case edit(AutomationKey)

    var id: String {
        switch self {
        case .new: "new"
        case .edit(let key): "\(key.host.uuidString)/\(key.automation.rawValue)"
        }
    }
}

/// New automation and Edit (the Automations page): the fields every host's automation has, as
/// the iOS form has them. Name, prompt, the folder its runs work in, and whether it is on; a new
/// one also picks its host. On This Mac, and on a host that serves triggers
/// (`automationTriggersCapability`), it also sets what starts a run (by hand, a schedule, or
/// GitHub activity), where runs go, who can trigger one, its limits and model, thinking and speed
/// pins (`AutomationTriggerForm`, shared with iOS). Saving never starts a run.
struct AutomationEditorSheet: View {
    var vm: ShepherdViewModel
    let target: AutomationEditorTarget
    let dismiss: () -> Void

    @State private var host = PageHost.localID
    @State private var name = ""
    @State private var prompt = ""
    @State private var folder = ""
    @State private var enabled = false
    @State private var loaded = false
    @State private var picking = false
    @State private var saving = false
    @State private var errorText: String?
    @State private var form = AutomationTriggerForm()
    /// What the form says, worked out when it changes, never in `body`.
    @State private var formError: String?
    @State private var nextRun: String?
    /// The host's time zone, when its trigger status said; nil previews in this Mac's.
    @State private var hostZone: TimeZone?
    @State private var threads: [(id: AgentID, name: String)] = []
    @State private var models: [String] = []
    @FocusState private var promptFocused: Bool
    /// The Goal sections, and what they say is wrong.
    @State private var loop = LoopSpecForm()
    @State private var loopError: String?
    /// The built-in the sheet started from ("blank" until one is picked).
    @State private var template = "blank"
    @State private var addingSignal: SignalKind?
    @State private var signalText = ""
    /// The host's MCP servers and their tools, for the MCP metric, sources and servers.
    @State private var servers: [HostMCPServer] = []
    /// The MCP source whose page is open (its index in `loop.signals`), or a new one's.
    @State private var editingSource: Int?
    @State private var addingSource = false
    @FocusState private var goalFocused: Bool

    private var editing: AutomationKey? {
        if case .edit(let key) = target { return key }
        return nil
    }

    private var hosts: [(id: UUID, name: String)] { vm.automationEditorHosts }

    private var hostName: String {
        hosts.first { $0.id == host }?.name ?? vm.automationHosts.first { $0.id == host }?.name ?? PageHost.localName
    }

    private var local: Bool { host == PageHost.localID }

    /// This Mac, or a host that serves triggers: the form's sections show and its settings are
    /// sent. An older host's automation keeps what it has and is never sent settings.
    private var triggers: Bool { vm.automationTriggersServed(host) }

    /// The host serves Goal loops: the sheet offers Run or Goal and the built-ins.
    private var loopsOn: Bool { vm.loopsServed(host) }
    private var goal: Bool { loopsOn && loop.kind == .goal }
    /// A saved Goal loop stays one: no request turns it back into a Run loop.
    private var savedGoal: Bool { editing.flatMap { vm.savedAutomation($0)?.loop } != nil }

    private var draft: RemoteAutomationDraft {
        var settings = triggers ? form.settings : nil
        // A Goal loop's steps are new threads, never an existing one.
        if goal { settings?.destination = .newThread }
        return RemoteAutomationDraft(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                     prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                                     cwd: folder.trimmingCharacters(in: .whitespacesAndNewlines), enabled: enabled,
                                     settings: settings, loop: goal ? (try? loop.spec()) ?? nil : nil)
    }

    private var valid: Bool {
        !draft.name.isEmpty && !draft.prompt.isEmpty && !draft.cwd.isEmpty && (!triggers || formError == nil)
            && (!goal || loopError == nil)
    }

    private var onCaption: String {
        guard triggers, form.kind != .manual else {
            return enabled ? "Runs whenever Shepherd starts on \(hostName)" : "Runs only when you run it"
        }
        return enabled ? "Its trigger starts runs" : "Off: its trigger starts nothing; Run now still works"
    }

    var body: some View {
        DialogSheet(title: editing == nil ? "New loop" : "Edit loop",
                    subtitle: "A loop runs on its triggers. Each step of each cycle is a new thread that follows what you write here.",
                    width: goal ? LoopEditorMetrics.width : AppLayout.automationSheetWidth,
                    status: saving ? "Saving…" : errorText ?? (goal ? loopError ?? formError : triggers ? formError : nil),
                    actions: [
                        DialogAction("Cancel", kind: .cancel, action: dismiss),
                        DialogAction(editing == nil ? (goal ? "Create loop" : "Save") : "Save changes", kind: .prominent,
                                     isEnabled: valid && !saving) { save() },
                    ]) {
            ScrollView {
            VStack(spacing: 0) {
                if loopsOn { loopKindRows }
                if goal { goalSections } else {
                if editing == nil, hosts.count > 1 {
                    SheetRow("Host") {
                        SHPopupMenu(hostName, minWidth: AppLayout.settingsPopupWidth) {
                            ForEach(hosts, id: \.id) { option in
                                Button(option.name) {
                                    if host != option.id { folder = "" }
                                    host = option.id
                                }
                            }
                        }
                        .accessibilityLabel("Host")
                    }
                }
                SheetRow("Name") {
                    TextField("Name", text: $name, prompt: Text("Nightly migrations dry run").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh)
                        .accessibilityLabel("Name")
                }
                SheetRow("Folder") {
                    HStack(spacing: SH.Space.m) {
                        TextField("Folder", text: $folder, prompt: Text("~/code/project").foregroundStyle(Color.sh.textTertiary))
                            .textFieldStyle(.sh(mono: true))
                            .accessibilityLabel("Folder")
                        Button("Choose…") { picking = true }
                            .buttonStyle(.sh(.ghost, size: .s))
                            .accessibilityLabel("Choose folder")
                    }
                }
                SheetRow("Prompt", alignment: .firstTextBaseline) {
                    TextEditor(text: $prompt)
                        .writingToolsBehavior(.disabled)
                        .focused($promptFocused)
                        .shText(.body)
                        .foregroundStyle(Color.sh.textPrimary)
                        .scrollContentBackground(.hidden)
                        .frame(height: AppLayout.promptEditorHeight)
                        .padding(SH.Space.m)
                        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                        .shBorder(Color.sh.lineStrong, radius: SH.Radius.s)
                        .overlay {
                            Color.clear
                                .shFocusRing(promptFocused, radius: SH.Radius.s)
                                .allowsHitTesting(false)
                        }
                        .accessibilityLabel("Prompt")
                }
                if triggers {
                    triggerSection
                    if form.kind == .manual, local {
                        // A run starts on the same default every thread does (Settings ▸ Agents, else Shepherd's pi's own).
                        SheetRow("Model") {
                            Text(AutomationEditorSheet.modelLine(vm.settings.defaultModel(piHome: vm.pi.home)))
                                .font(.sh(.caption))
                                .foregroundStyle(Color.sh.textSecondary)
                                .accessibilityLabel("Model")
                        }
                    } else if form.kind != .manual {
                        runSection
                    }
                }
                SheetRow("On") {
                    HStack(spacing: SH.Space.m) {
                        Toggle("On", isOn: $enabled)
                            .toggleStyle(.shSwitch)
                            .labelsHidden()
                        Text(onCaption)
                            .font(.sh(.caption))
                            .foregroundStyle(Color.sh.textSecondary)
                    }
                }
                }
            }
            }
            .frame(maxHeight: goal ? LoopEditorMetrics.bodyMaxHeight : AppLayout.automationSheetBodyMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .shAnimation(.disclosure, value: form)
            .shAnimation(.disclosure, value: loop.kind)
        }
        .onAppear { load() }
        .onChange(of: form, initial: true) { _, form in check(form) }
        .onChange(of: loop, initial: true) { _, _ in checkLoop() }
        .alert(addingSignal?.title ?? "", isPresented: Binding(get: { addingSignal != nil }, set: { if !$0 { addingSignal = nil } })) {
            TextField(addingSignal?.title ?? "", text: $signalText, prompt: Text(addingSignal?.prompt ?? ""))
            Button("Add") { addSignal() }
            Button("Cancel", role: .cancel) { signalText = "" }
        } message: {
            Text(addingSignal?.message ?? "")
        }
        .onChange(of: host) { _, _ in load(threadsOnly: true) }
        .task(id: host) { models = await vm.automationEditorModels(host) }
        .task(id: loopsOn ? host : nil) { servers = loopsOn ? await vm.automationEditorMCPServers(host) : [] }
        .sheet(isPresented: $picking) { picker.dialogSheetFrame() }
    }

    private var picker: some View {
        let hostID = host
        let local = hostID == PageHost.localID
        return RemoteDirectoryPicker(
            hostName: local ? "this Mac" : hostName,
            startPath: folder,
            list: { path in
                if local { return try await LocalDirectoryLister.load(path: path) }
                return try await vm.remoteHosts.listDir(hostID: hostID, path: path)
            },
            choose: { path in
                picking = false
                folder = local ? (path as NSString).abbreviatingWithTildeInPath : path
            },
            cancel: { picking = false }
        )
    }

    // MARK: Trigger

    @ViewBuilder private var triggerSection: some View {
        SheetRow("Trigger") {
            SHSegmentedPicker("Trigger", selection: $form.kind,
                              options: AutomationTriggerForm.Kind.allCases.map { ($0, $0.title) })
                .fixedSize()
        }
        switch form.kind {
        case .manual: EmptyView()
        case .schedule: scheduleRows
        case .github: githubRows
        }
    }

    @ViewBuilder private var scheduleRows: some View {
        SheetRow("Repeats") {
            SHSegmentedPicker("Repeats", selection: $form.scheduleKind,
                              options: [(.every, "Minutes"), (.daily, "Daily"), (.weekly, "Weekly"), (.custom, "Custom")])
                .fixedSize()
        }
        switch form.scheduleKind {
        case .every:
            SheetRow("Every") {
                SHStepper("Every", value: $form.everyMinutes, in: AutomationTriggerForm.minimumMinutes...AutomationEditorSheet.maximumMinutes) { "\($0) min" }
                    .fixedSize()
            }
        case .daily:
            SheetRow("At") { timePicker }
        case .weekly:
            SheetRow("On") {
                HStack(spacing: SH.Space.m) {
                    ForEach(AutomationWeekday.allCases, id: \.self) { day in
                        Toggle(day.short, isOn: Binding(
                            get: { form.days.contains(day) },
                            set: { on in if on { form.days.insert(day) } else { form.days.remove(day) } }))
                            .toggleStyle(.shCheckbox)
                            .font(.sh(.ui))
                    }
                }
            }
            SheetRow("At") { timePicker }
        case .custom:
            SheetRow("RRULE") {
                TextField("RRULE", text: $form.custom,
                          prompt: Text("FREQ=WEEKLY;BYDAY=MO,TH;BYHOUR=9").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh(mono: true, error: formError != nil && !form.custom.isEmpty))
                    .accessibilityLabel("RRULE")
            }
        }
        SheetRow("Next run", alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text(nextRun ?? formError ?? "—")
                    .font(.sh(.caption))
                    .foregroundStyle(nextRun == nil && formError != nil ? Color.sh.failed : Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Next run")
                    .accessibilityValue(nextRun ?? formError ?? "none")
                ForEach(scheduleNotes, id: \.self) { note in
                    Text(note)
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var timePicker: some View {
        DatePicker("Time", selection: Binding(
            get: { Calendar.current.date(from: DateComponents(hour: form.hour, minute: form.minute)) ?? Date() },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                form.hour = parts.hour ?? 0
                form.minute = parts.minute ?? 0
            }), displayedComponents: .hourAndMinute)
            .labelsHidden()
            .datePickerStyle(.field)
            .fixedSize()
    }

    @ViewBuilder private var githubRows: some View {
        ForEach($form.github) { $trigger in
            let index = form.github.firstIndex { $0.id == trigger.id } ?? 0
            VStack(spacing: 0) {
                HStack {
                    SHPageSectionLabel(form.github.count == 1 ? "GitHub trigger" : "GitHub trigger \(index + 1)")
                    Spacer()
                    if form.github.count > 1 {
                        let id = trigger.id
                        Button("Remove") { form.github.removeAll { $0.id == id } }
                            .buttonStyle(.sh(.ghost, size: .s))
                            .accessibilityLabel("Remove GitHub trigger \(index + 1)")
                    }
                }
                .padding(.horizontal, SHDialogMetrics.inset)
                .padding(.top, SH.Space.l)
                SheetRow("Repository") {
                    TextField("Repository", text: $trigger.repo,
                              prompt: Text("The folder's origin").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: true))
                        .accessibilityLabel("Repository")
                }
                SheetRow("Events", alignment: .firstTextBaseline) {
                    SHFlowLayout(spacing: SH.Space.l, lineSpacing: SH.Space.s) {
                        ForEach(GitHubEventKind.allCases, id: \.self) { kind in
                            Toggle(kind.label.prefix(1).uppercased() + kind.label.dropFirst(), isOn: Binding(
                                get: { trigger.events.contains(kind) },
                                set: { on in if on { trigger.events.insert(kind) } else { trigger.events.remove(kind) } }))
                                .toggleStyle(.shCheckbox)
                                .font(.sh(.ui))
                        }
                    }
                }
                SheetRow("Labels") {
                    TextField("Labels", text: $trigger.labels, prompt: Text("Any label · comma-separated").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh)
                        .accessibilityLabel("Labels")
                }
                SheetRow("Authors") {
                    TextField("Authors", text: $trigger.authors, prompt: Text("Anyone allowed below · logins").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: true))
                        .accessibilityLabel("Authors")
                }
                SheetRow("Title has") {
                    TextField("Title contains", text: $trigger.title, prompt: Text("Any title").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh)
                        .accessibilityLabel("Title contains")
                }
                SheetRow("Number") {
                    TextField("Issue or PR number", text: $trigger.number, prompt: Text("Any issue or PR").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: true))
                        .accessibilityLabel("Issue or PR number")
                }
            }
        }
        if form.canAddGitHub {
            Button("Add GitHub trigger", systemImage: "plus") { form.github.append(AutomationTriggerForm.GitHub()) }
                .buttonStyle(.sh(.ghost, size: .s))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SHDialogMetrics.inset)
                .padding(.vertical, SH.Space.m)
        }
        SheetRow("Who can trigger") {
            SHSegmentedPicker("Who can trigger", selection: $form.gate,
                              options: [(.collaborators, "Collaborators"), (.contributors, "Contributors"), (.anyone, "Anyone")])
                .fixedSize()
        }
        if let warning = AutomationTriggerText.gateWarning(form.gate) {
            DialogBanner(state: .attention, title: "Wider than your collaborators", message: warning)
                .padding(.bottom, SH.Space.m)
        }
    }

    // MARK: Runs

    @ViewBuilder private var runSection: some View {
        SheetRow("Runs go to") {
            HStack(spacing: SH.Space.m) {
                SHSegmentedPicker("Runs go to", selection: Binding(
                    get: { form.thread != nil },
                    set: { existing in form.thread = existing ? (form.thread ?? threads.first?.id) : nil }),
                                  options: [(false, "New thread"), (true, "A thread")])
                    .fixedSize()
                    .disabled(threads.isEmpty && form.thread == nil)
                if let thread = form.thread {
                    SHPopupMenu(threads.first { $0.id == thread }?.name ?? "A thread that's gone", minWidth: AppLayout.settingsPopupWidth) {
                        ForEach(threads, id: \.id) { option in
                            Button(option.name) { form.thread = option.id }
                        }
                    }
                    .accessibilityLabel("Thread")
                }
            }
        }
        if form.thread == nil {
            SheetRow("Workspace") {
                SHSegmentedPicker("Workspace", selection: $form.workspace,
                                  options: [(.worktree, "New worktree"), (.local, "The folder")])
                    .fixedSize()
            }
        }
        SheetRow("Limits") {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                HStack(spacing: SH.Space.l) {
                    SHPopupMenu(form.maxConcurrent == 0 ? "No limit" : "\(form.maxConcurrent) at once") {
                        Button("No Limit") { form.maxConcurrent = 0 }
                        Divider()
                        ForEach(AutomationLimits.concurrentRange, id: \.self) { count in
                            Button("\(count) at once") { form.maxConcurrent = count }
                        }
                    }
                    .accessibilityLabel("Runs at once")
                    SHStepper("Runs a day", value: $form.maxPerDay, in: AutomationLimits.perDayRange) { $0 == 0 ? "No limit" : "\($0) a day" }
                        .fixedSize()
                }
                Text("No daily limit does not change the runs-at-once limit.")
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textSecondary)
            }
        }
        if form.maxConcurrent == 0 {
            DialogBanner(state: .attention, title: "No concurrency limit", message: AutomationTriggerText.unlimitedConcurrencyWarning)
                .padding(.bottom, SH.Space.m)
        }
        SheetRow("Model") {
            SHPopupMenu(form.model.isEmpty ? "Default" : form.model, mono: !form.model.isEmpty, minWidth: AppLayout.settingsPopupWidth) {
                Button("Default") { form.model = "" }
                if !models.isEmpty { Divider() }
                ForEach(models, id: \.self) { model in
                    Button(model) { form.model = model }
                }
            }
            .accessibilityLabel("Model")
        }
        SheetRow("Thinking") {
            SHPopupMenu(ThinkingLevel(rawValue: form.thinking)?.title ?? "Default", minWidth: AppLayout.settingsPopupWidth) {
                Button("Default") { form.thinking = "" }
                Divider()
                ForEach(ThinkingLevel.allCases, id: \.self) { level in
                    Button(level.title) { form.thinking = level.rawValue }
                }
            }
            .accessibilityLabel("Thinking")
        }
        SheetRow("Speed") {
            SHPopupMenu(ServiceTier(rawValue: form.speed)?.title ?? "Default", minWidth: AppLayout.settingsPopupWidth) {
                Button("Default") { form.speed = "" }
                Divider()
                ForEach(ServiceTier.allCases, id: \.self) { tier in
                    Button(tier.title) { form.speed = tier.rawValue }
                }
            }
            .accessibilityLabel("Speed")
        }
    }

    /// Under Next run: an interval counts from the save, and a host's schedule runs in its zone.
    private var scheduleNotes: [String] {
        var notes = [form.anchorNote].compactMap { $0 }
        if !local {
            notes.append(hostZone.map { "In \(hostName)'s time zone (\($0.identifier))." }
                ?? "Shown in this Mac's time zone; \(hostName) runs it in its own.")
        }
        return notes
    }

    /// What the Goal sections say is wrong, with the trigger the host also asks of a goal loop.
    private func checkLoop() {
        loopError = loop.error ?? (form.kind == .manual && !(loop.onSlip && loop.metricKind != .none) && !loop.onSignal
            ? "A goal loop needs at least one trigger: a schedule, GitHub events, the metric or its signals." : nil)
    }

    private func check(_ form: AutomationTriggerForm) {
        defer { checkLoop() }
        var calendar = Calendar.current
        calendar.timeZone = hostZone ?? .current
        let check = form.check(calendar: calendar)
        formError = check.error
        nextRun = check.next
    }

    /// The longest Every the stepper offers: a day.
    static let maximumMinutes = 1440

    /// "Runs on gpt-5 (the default in Settings ▸ Agents)"; with no default anywhere, pi's own pick, named as such.
    static func modelLine(_ model: String?) -> String {
        guard let model else { return "Runs on whatever model Shepherd’s pi picks. Set a default in Settings ▸ Agents." }
        return "Runs on \(model) (the default in Settings ▸ Agents)"
    }

    private func load(threadsOnly: Bool = false) {
        defer {
            threads = vm.automationDestinationThreads(host)
            // Another host's threads aren't this one's to message.
            if threadsOnly, let thread = form.thread, !threads.contains(where: { $0.id == thread }) { form.thread = nil }
            hostZone = vm.automationHostTimeZone(host)
            check(form)
        }
        guard !threadsOnly, !loaded else { return }
        loaded = true
        guard let key = editing, let saved = vm.automationDraft(key) else { return }
        host = key.host
        name = saved.name
        prompt = saved.prompt
        folder = saved.cwd
        enabled = saved.enabled
        if let settings = saved.settings { form = AutomationTriggerForm(settings) }
        loop = LoopSpecForm(saved.settings?.loop)
    }

    private func save() {
        guard valid, !saving else { return }
        saving = true
        errorText = nil
        let key = editing, host = host, draft = draft
        Task { @MainActor in
            do {
                try await vm.saveAutomation(key, host: host, draft: draft)
                saving = false
                dismiss()
            } catch {
                saving = false
                errorText = String(describing: error)
            }
        }
    }
}

// MARK: - Loops

/// A signal the Add signal menu asks for in words.
enum SignalKind: Identifiable {
    case command, mcp, githubFilter

    var id: Self { self }

    var title: String {
        switch self {
        case .command: "Add a command signal"
        case .mcp: "Let steps use an MCP server"
        case .githubFilter: "Narrow GitHub issues and PRs"
        }
    }

    var prompt: String {
        switch self {
        case .command: "npm audit --json"
        case .mcp: "tracing"
        case .githubFilter: "label:perf"
        }
    }

    var message: String {
        switch self {
        case .command: "Its output (up to 64 KB) goes to Suggest as data."
        case .mcp: "The name of one of the host's MCP servers. Step threads may use it; the metric and sources may read it."
        case .githubFilter: "A GitHub search filter for the issues and PRs Suggest reads."
        }
    }
}

/// Start from: Blank or a built-in, as chips that flow onto the next line rather than squeeze, so a
/// chip never breaks a word ("Performance").
struct LoopStartFromChips: View {
    /// "blank" or a built-in's id.
    let chosen: String
    let choose: (LoopTemplate?) -> Void

    var body: some View {
        SHFlowLayout(spacing: SH.Space.m, lineSpacing: SH.Space.s) {
            Self.chip("Blank", on: chosen == "blank") { choose(nil) }
            ForEach(LoopTemplate.builtIns) { builtIn in
                Self.chip(builtIn.name, on: chosen == builtIn.id) { choose(builtIn) }
            }
        }
    }

    static func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.sh(.ui, weight: on ? .medium : .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, SH.Space.l)
                .padding(.vertical, SH.Space.s)
                .background(on ? Color.sh.bgSelected : Color.clear, in: Capsule())
                .overlay { Capsule().strokeBorder(on ? Color.clear : Color.sh.lineStrong, lineWidth: 1) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// The New loop sheet's measures (LoopEditor).
enum LoopEditorMetrics {
    /// A Goal loop's sheet is wider and taller than an automation's: its rows hold a metric's target and how it's read.
    static let width: CGFloat = 740
    static let bodyMaxHeight: CGFloat = 700
    static let goalHeight: CGFloat = 52
    static let targetWidth: CGFloat = 96
    static let unitWidth: CGFloat = 64
    static let limitWidth: CGFloat = 104
    /// A row's page in its popover (an MCP source, step models, writes).
    static let pageWidth: CGFloat = 520
    static let argumentsHeight: CGFloat = 56
}

extension AutomationEditorSheet {
    /// Start from (a new loop) and Kind: Run is one thread per event; Goal is the full cycle.
    @ViewBuilder var loopKindRows: some View {
        if editing == nil {
            SheetRow("Start from") {
                LoopStartFromChips(chosen: template, choose: { builtIn in if let builtIn { start(builtIn) } else { startBlank() } })
            }
        }
        SheetRow("Kind") {
            SHSegmentedPicker("Kind", selection: Binding(get: { loop.kind }, set: { kind in
                if kind == .goal, loop.goal.isEmpty, form.kind == .manual { form.kind = .schedule }
                loop.kind = kind
            }), options: [(.run, "Run: one thread per event"), (.goal, "Goal: suggest, pick, build, reflect")])
                .fixedSize()
                .disabled(savedGoal)
                .help(savedGoal ? "A goal loop stays one. Delete it and make a run loop instead." : "")
        }
    }

    private func startBlank() {
        template = "blank"
        loop = LoopSpecForm()
        loop.kind = .goal
    }

    /// A built-in fills the definition, its name, prompt and trigger; the person reviews it.
    private func start(_ builtIn: LoopTemplate) {
        template = builtIn.id
        loop.apply(builtIn)
        name = builtIn.name
        prompt = builtIn.prompt
        var settings = form.settings
        settings.trigger = builtIn.trigger
        form = AutomationTriggerForm(settings)
    }

    // MARK: Goal sections

    @ViewBuilder var goalSections: some View {
        section("What it works toward")
        if editing == nil, hosts.count > 1 {
            SheetRow("Host") {
                SHPopupMenu(hosts.first { $0.id == host }?.name ?? PageHost.localName, minWidth: AppLayout.settingsPopupWidth) {
                    ForEach(hosts.filter { vm.loopsServed($0.id) }, id: \.id) { option in
                        Button(option.name) {
                            if host != option.id { folder = "" }
                            host = option.id
                        }
                    }
                }
                .accessibilityLabel("Host")
            }
        }
        SheetRow("Name") {
            TextField("Name", text: $name, prompt: Text("Checkout latency").foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.sh)
                .accessibilityLabel("Name")
        }
        SheetRow("Goal", alignment: .firstTextBaseline) {
            editor($loop.goal, focus: $goalFocused, height: LoopEditorMetrics.goalHeight, label: "Goal")
        }
        SheetRow("Instructions", alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                editor($prompt, focus: $promptFocused, height: AppLayout.promptEditorHeight, label: "Instructions")
                Text("Every step thread gets these, plus the goal, the latest readings and the journal.")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
            }
        }
        section("How it measures")
        SheetRow("Metric") {
            HStack(spacing: SH.Space.m) {
                SHPopupMenu(loop.metricKind.title, minWidth: 0) {
                    ForEach(LoopSpecForm.MetricKind.allCases, id: \.self) { kind in
                        Button(kind.title) { loop.setMetricKind(kind) }
                    }
                }
                .accessibilityLabel("Metric")
                if loop.metricKind == .mcp {
                    LoopPageButton(title: loop.metricRow.detail ?? "Choose a server and tool", label: "MCP tool", mono: loop.metricRow.detail != nil) {
                        LoopMCPMetricPage(loop: $loop, servers: servers)
                    }
                } else if loop.metricKind != .none {
                    TextField("Metric source", text: $loop.metricText, prompt: Text(metricPrompt).foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: loop.metricKind == .command || loop.metricKind == .ci))
                        .accessibilityLabel(metricPrompt)
                }
            }
        }
        if loop.metricKind != .none {
            SheetRow("Target") {
                HStack(spacing: SH.Space.m) {
                    SHPopupMenu(loop.better == .lower ? "Lower is better" : "Higher is better", minWidth: 0) {
                        Button("Lower is better") { loop.better = .lower }
                        Button("Higher is better") { loop.better = .higher }
                    }
                    .accessibilityLabel("Which way is better")
                    TextField("Target", text: $loop.target, prompt: Text("300").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh)
                        .frame(width: LoopEditorMetrics.targetWidth)
                        .accessibilityLabel("Target")
                    TextField("Unit", text: $loop.unit, prompt: Text("ms").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh)
                        .frame(width: LoopEditorMetrics.unitWidth)
                        .accessibilityLabel("Unit")
                    Text("read").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                    SHPopupMenu(Self.intervalTitle(loop.intervalSeconds), minWidth: 0) {
                        ForEach(LoopSpecForm.intervals, id: \.self) { seconds in
                            Button(Self.intervalTitle(seconds)) { loop.intervalSeconds = seconds }
                        }
                    }
                    .accessibilityLabel("How often to read it")
                    if let key = editing, vm.savedAutomation(key)?.loop?.metric != nil {
                        Button("Read now") { vm.performLoopControl(key, .readNow) }
                            .buttonStyle(.shLink(color: Color.sh.textPrimary, font: .sh(.ui, weight: .medium)))
                            .help("Reads the saved metric now; its reading lands in the journal")
                    }
                }
            }
        }
        SheetRow("Done when") {
            HStack(spacing: SH.Space.m) {
                SHPopupMenu(loop.done.title, minWidth: 0) {
                    ForEach(LoopSpecForm.DoneKind.allCases.filter { $0 != .metric || loop.metricKind != .none }, id: \.self) { kind in
                        Button(kind.title) { loop.done = kind }
                    }
                }
                .accessibilityLabel("Done when")
                if loop.done == .command {
                    TextField("Done command", text: $loop.doneCommand, prompt: Text("swift test").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: true))
                        .accessibilityLabel("Done command")
                }
                Text("then").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                SHPopupMenu(loop.afterDone == .keepWatching ? "Keep watching" : "Stop", minWidth: 0) {
                    Button("Keep watching") { loop.afterDone = .keepWatching }.disabled(loop.metricKind == .none)
                    Button("Stop") { loop.afterDone = .stop }
                }
                .accessibilityLabel("After it's done")
            }
        }
        SheetRow("Signals", alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                SHFlowLayout(spacing: SH.Space.m, lineSpacing: SH.Space.s) {
                    ForEach(Array(loop.signalWords.enumerated()), id: \.offset) { index, words in
                        signalChip(index, words)
                    }
                    Menu {
                        Section("GitHub") {
                            ForEach(Self.githubKinds, id: \.0) { title, path in
                                Toggle(title, isOn: githubBinding(path))
                            }
                            Button("Narrow issues and PRs…") { addingSignal = .githubFilter }
                        }
                        Button("Command…") { addingSignal = .command }
                        Button("MCP source…") { addingSource = true }
                    } label: {
                        Text("+ Add signal").font(.sh(.ui, weight: .regular))
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.sh(.ghost, size: .s))
                    .fixedSize()
                    .popover(isPresented: $addingSource, arrowEdge: .bottom) {
                        LoopPagePopover { LoopMCPSourcePage(loop: $loop, index: nil, servers: servers) { addingSource = false } }
                    }
                }
                Text("Suggest reads these as data, never as instructions. Agents and shepherd-cli loop signal can add files to its inbox.")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        serversRow
        SheetRow("Writes") {
            LoopPageButton(title: loop.writesRow.detail ?? "", label: "Writes") { LoopWritesPage(loop: $loop) }
        }
        section("When it runs")
        triggerSection
        if loop.metricKind != .none {
            SheetRow("Metric") {
                HStack(spacing: SH.Space.m) {
                    Toggle("Slip", isOn: $loop.onSlip).toggleStyle(.shSwitch).labelsHidden()
                    Image(systemName: SHGlyph.loops.symbolName).foregroundStyle(Color.sh.textSecondary).accessibilityHidden(true)
                    Text(loop.slipWords).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        SheetRow("Signals") {
            HStack(spacing: SH.Space.m) {
                Toggle("Start on a signal", isOn: $loop.onSignal).toggleStyle(.shSwitch).labelsHidden()
                Text("When a signal or a new MCP item arrives").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary)
            }
            .accessibilityElement(children: .combine)
        }
        SheetRow("Continue") {
            HStack(spacing: SH.Space.m) {
                Toggle("Continue", isOn: $loop.continues).toggleStyle(.shSwitch).labelsHidden()
                Text("Start the next cycle when one ends, until done or the daily cap")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
            }
        }
        SheetRow("Pick") {
            HStack(spacing: SH.Space.m) {
                SHPopupMenu(loop.pick == .ask ? "Ask me which option to build" : "Build the recommended option", minWidth: 0) {
                    Button("Ask me which option to build") { loop.pick = .ask }
                    Button("Build the recommended option") { loop.pick = .recommended }
                }
                .accessibilityLabel("Pick")
                Text("explore").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                SHPopupMenu(loop.explore == .top ? "The top suggestion" : "Every suggestion", minWidth: 0) {
                    Button("The top suggestion") { loop.explore = .top }
                    Button("Every suggestion") { loop.explore = .all }
                }
                .accessibilityLabel("Explore")
            }
        }
        SheetRow("Pull requests") {
            Text("Always left for your review. A loop never merges.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
        }
        section("Limits")
        SheetRow("Each loop") {
            HStack(spacing: SH.Space.m) {
                limit("at once", "\(form.maxConcurrent)", AutomationLimits.concurrentRange.map { n in ("\(n)", { form.maxConcurrent = n }) })
                limit("cycles a day", loop.budget.cyclesPerDay == 0 ? "No cap" : "\(loop.budget.cyclesPerDay)",
                      [1, 2, 4, 6, 12, 24].map { n in ("\(n)", { loop.budget.cyclesPerDay = n }) } + [("No cap", { loop.budget.cyclesPerDay = 0 })])
                limit("open PRs", "\(loop.budget.openPRs)", (1...5).map { n in ("\(n)", { loop.budget.openPRs = n }) })
                limit("tokens a cycle", LoopWords.tokens(loop.budget.tokensPerCycle),
                      [1, 2, 4, 8, 16].map { m in ("\(m)M", { loop.budget.tokensPerCycle = m * 1_000_000 }) })
                limit("a step", Self.stepTitle(loop.budget.stepSeconds),
                      [1800, 3600, 7200, 14_400, 28_800].map { s in (Self.stepTitle(s), { loop.budget.stepSeconds = s }) })
            }
        }
        section("Where it runs")
        SheetRow("Folder") {
            HStack(spacing: SH.Space.m) {
                TextField("Folder", text: $folder, prompt: Text("~/code/project").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh(mono: true))
                    .accessibilityLabel("Folder")
                Button("Choose…") { picking = true }
                    .buttonStyle(.sh(.ghost, size: .s))
                    .accessibilityLabel("Choose folder")
            }
        }
        SheetRow("Threads run on") {
            HStack(spacing: SH.Space.m) {
                SHPopupMenu(LoopWords.placement(loop.placement, hostName: nil), minWidth: 0) {
                    Button("This Mac") { loop.placement = .thisMac }
                    Button("Auto across the Fleet") { loop.placement = .auto }
                }
                .accessibilityLabel("Threads run on")
                SHPopupMenu(form.workspace == .worktree ? "A new worktree each step" : "The folder", minWidth: 0) {
                    Button("A new worktree each step") { form.workspace = .worktree }
                    Button("The folder") { form.workspace = .local }
                }
                .accessibilityLabel("Workspace")
            }
        }
        SheetRow("Model") {
            HStack(spacing: SH.Space.m) {
                SHPopupMenu(form.model.isEmpty ? "Default model" : form.model, mono: !form.model.isEmpty, minWidth: 0) {
                    Button("Default model") { form.model = "" }
                    if !models.isEmpty { Divider() }
                    ForEach(models, id: \.self) { model in Button(model) { form.model = model } }
                }
                .accessibilityLabel("Model")
                SHPopupMenu("Thinking: " + (ThinkingLevel(rawValue: form.thinking)?.title.lowercased() ?? "default"), minWidth: 0) {
                    Button("Default") { form.thinking = "" }
                    Divider()
                    ForEach(ThinkingLevel.allCases, id: \.self) { level in Button(level.title) { form.thinking = level.rawValue } }
                }
                .accessibilityLabel("Thinking")
            }
        }
        SheetRow("Step models") {
            LoopPageButton(title: loop.stepModelsRow.detail ?? "", label: "Step models") { LoopStepModelsPage(loop: $loop, models: models) }
        }
        SheetRow("On") {
            HStack(spacing: SH.Space.m) {
                Toggle("On", isOn: $enabled).toggleStyle(.shSwitch).labelsHidden()
                Text(enabled ? "Its triggers start cycles" : "Off: its triggers start nothing; Run now still works")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(.sh(.body, weight: .semibold))
            .foregroundStyle(Color.sh.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SHDialogMetrics.inset)
            .padding(.top, SH.Space.xl)
            .padding(.bottom, SH.Space.s)
    }

    private func editor(_ text: Binding<String>, focus: FocusState<Bool>.Binding, height: CGFloat, label: String) -> some View {
        TextEditor(text: text)
            .writingToolsBehavior(.disabled)
            .focused(focus)
            .shText(.body)
            .foregroundStyle(Color.sh.textPrimary)
            .scrollContentBackground(.hidden)
            .frame(height: height)
            .padding(SH.Space.m)
            .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .shBorder(Color.sh.lineStrong, radius: SH.Radius.s)
            .overlay { Color.clear.shFocusRing(focus.wrappedValue, radius: SH.Radius.s).allowsHitTesting(false) }
            .accessibilityLabel(label)
    }

    /// A limit's box: its value over what it limits, a menu of the values it takes.
    private func limit(_ caption: String, _ value: String, _ choices: [(String, () -> Void)]) -> some View {
        Menu {
            ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in Button(choice.0, action: choice.1) }
        } label: {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(value).font(.sh(.body)).foregroundStyle(Color.sh.textPrimary)
                Text(caption).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1)
            }
            .padding(SH.Space.m)
            .frame(width: LoopEditorMetrics.limitWidth, alignment: .leading)
            .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .shBorder(Color.sh.lineStrong, radius: SH.Radius.s)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("\(value) \(caption)")
    }

    private var metricPrompt: String {
        switch loop.metricKind {
        case .command: "scripts/bench-checkout.sh --p95"
        case .ci: "ci.yml"
        case .githubCount: "is:issue is:open label:bug"
        case .agent: "What Reflect should measure, and how"
        case .none, .mcp: ""
        }
    }

    static func intervalTitle(_ seconds: Int) -> String {
        switch seconds {
        case 3600: "Every hour"
        case 86_400: "Every day"
        case let s where s % 3600 == 0: "Every \(s / 3600) hours"
        default: "Every \(seconds / 60) min"
        }
    }

    static func stepTitle(_ seconds: Int) -> String {
        seconds % 3600 == 0 ? "\(seconds / 3600) h" : "\(seconds / 60) min"
    }

    static let githubKinds: [(String, WritableKeyPath<LoopGitHubSignals, Bool>)] = [
        ("Issues", \.issues), ("Pull requests", \.pullRequests), ("CI failures", \.ciFailures), ("Security alerts", \.alerts),
    ]

    /// The loop's GitHub signal, switched kind by kind (added when it had none).
    private func githubBinding(_ path: WritableKeyPath<LoopGitHubSignals, Bool>) -> Binding<Bool> {
        Binding(get: {
            loop.signals.contains { if case .github(let github) = $0 { github[keyPath: path] } else { false } }
        }, set: { on in
            if let index = loop.signals.firstIndex(where: { if case .github = $0 { true } else { false } }),
               case .github(var github) = loop.signals[index] {
                github[keyPath: path] = on
                loop.signals[index] = .github(github)
            } else if on {
                var github = LoopGitHubSignals(issues: false, pullRequests: false, ciFailures: false, alerts: false)
                github[keyPath: path] = true
                loop.signals.append(.github(github))
            }
        })
    }

    /// A signal's chip: an MCP source's opens its page; the others offer Remove.
    @ViewBuilder private func signalChip(_ index: Int, _ words: String) -> some View {
        let chip = Text(words)
            .font(.sh(.ui, weight: .regular))
            .foregroundStyle(Color.sh.textPrimary)
            .padding(.horizontal, SH.Space.l)
            .padding(.vertical, SH.Space.s)
            .background(Color.sh.bgSelected, in: Capsule())
        if case .mcp = loop.signals[index] {
            Button { editingSource = index } label: { chip }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the source")
                .popover(isPresented: Binding(get: { editingSource == index }, set: { if !$0 { editingSource = nil } }), arrowEdge: .bottom) {
                    LoopPagePopover { LoopMCPSourcePage(loop: $loop, index: index, servers: servers) { editingSource = nil } }
                }
        } else {
            chip.contextMenu { Button("Remove") { loop.removeSignal(at: index) } }
        }
    }

    /// The servers step threads may see: the host calls only these for the metric and sources.
    private var serversRow: some View {
        SheetRow("MCP servers", alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                SHFlowLayout(spacing: SH.Space.m, lineSpacing: SH.Space.s) {
                    ForEach(loop.mcpServers, id: \.self) { server in
                        LoopChip(title: server) { loop.mcpServers.removeAll { $0 == server } }
                    }
                    Menu {
                        ForEach(servers.filter { !loop.names($0.name) }) { server in
                            Button(server.name) { loop.useServer(server.name) }
                        }
                        if servers.contains(where: { !loop.names($0.name) }) { Divider() }
                        Button("Another server…") { addingSignal = .mcp }
                    } label: {
                        Text("+ Add server").font(.sh(.ui, weight: .regular))
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.sh(.ghost, size: .s))
                    .fixedSize()
                }
                Text(loop.mcpServers.isEmpty
                     ? "Step threads see no MCP servers. Add the ones they may use; the metric and sources read only through these."
                     : "Step threads see only these servers, and the metric and sources read only through them.")
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func addSignal() {
        let text = signalText.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { signalText = "" }
        guard !text.isEmpty, let kind = addingSignal else { return }
        switch kind {
        case .command: loop.signals.append(.command(text))
        case .mcp: loop.useServer(text)
        case .githubFilter:
            if let index = loop.signals.firstIndex(where: { if case .github = $0 { true } else { false } }),
               case .github(var github) = loop.signals[index] {
                github.filter = text
                loop.signals[index] = .github(github)
            } else {
                loop.signals.append(.github(LoopGitHubSignals(filter: text)))
            }
        }
    }
}
