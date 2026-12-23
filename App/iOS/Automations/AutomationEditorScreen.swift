import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A new automation, or an existing one's fields (presented): its name, the prompt each run
/// starts with, the host and folder it runs in (one of the host's spaces), and whether it is on.
/// On a host with `automationTriggersCapability` it also sets the trigger, where runs go, who can
/// fire them, the limits and the pins (`draft.settings`); an older host gets the old form and
/// never a setting. Save closes once the host took it.
struct AutomationEditorScreen: View {
    let host: UUID?
    let automation: AutomationID?
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @State private var draft = RemoteAutomationDraft(name: "", prompt: "", cwd: "", enabled: true)
    @State private var chosenHost: UUID?
    /// A new automation's id, minted once: saving again after an answer that never came back
    /// names the same automation, so it can never be saved twice.
    @State private var newID = AutomationID()
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?
    @State private var form = AutomationTriggerForm()
    @State private var check = AutomationTriggerForm.Check()
    @State private var scheduleNote: String?
    @State private var models = ModelListing(models: [], defaultModel: nil)
    /// A Goal loop's definition and the built-in it started from.
    @State private var loop = LoopSpecForm()
    @State private var template = "blank"
    /// The host's MCP servers and their tools, for a Goal loop's MCP metric, sources and servers.
    @State private var servers: [HostMCPServer] = []
    /// The Goal loop page pushed by the store (`AutomationsStore.editorPage`), not by a tap.
    @State private var page: LoopEditorPage?
    @FocusState private var focused: Field?

    private enum Field { case name, prompt }

    var body: some View {
        let store = AutomationsStore.of(hosts)
        let target = hosts.host(chosenHost ?? host ?? store.editableHosts.first?.id ?? UUID())
        let folders = AutomationFolders.of(target?.state.spaces ?? [], current: draft.cwd)
        let triggers = target?.supports(RemoteProtocol.automationTriggersCapability) == true
        // Schedules run in the host's zone: the preview is worked out there (else here, said so).
        let zone = store.zone(target?.id ?? UUID())
        // Loops on the host and `loops.v1`: Run or Goal and the built-ins. A host without them gets Run loops only.
        let loops = target.map { store.servesLoops($0.id) } ?? false
        let goal = loops && loop.kind == .goal
        let savedGoal = host.flatMap { host in automation.map { AutomationKey(host: host, automation: $0) } }.flatMap { store.saved($0)?.loop } != nil
        let canSave = target?.connectedClient != nil && target?.supports(RemoteProtocol.automationsCapability) == true
            && AutomationFolders.ready(draft) && !saving && (!triggers || check.error == nil) && (!goal || loop.error == nil)
        let retryModels: @MainActor () async -> Void = {
            if let again = await ModelCatalog.retry(on: target) { models = again }
        }
        Form {
            if loops, automation == nil {
                LoopTemplateChips(chosen: template) { start($0) }
            }
            if goal {
                // LoopEditorPhone: the name, kind and goal in one card, then a summary row per setting.
                LoopGoalCard(name: $draft.name, loop: $loop, savedGoal: savedGoal)
                LoopSummarySections(loop: loop, form: form)
            } else {
                Section {
                    TextField("Name", text: $draft.name)
                        .font(.sh(.ui))
                        .focused($focused, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focused = .prompt }
                        .accessibilityLabel("Loop name")
                } header: {
                    Text("Name")
                }
                if loops {
                    LoopKindSection(loop: $loop, savedGoal: savedGoal) {
                        // A Goal loop runs on a trigger: a new one starts on a schedule.
                        if loop.goal.isEmpty, form.kind == .manual { form.kind = .schedule }
                    }
                }
            }
            Section {
                TextEditor(text: $draft.prompt)
                    .font(.sh(.body))
                    .frame(minHeight: MobileLayout.automationPromptMinHeight)
                    .focused($focused, equals: .prompt)
                    .accessibilityLabel("Prompt")
            } header: {
                Text(goal ? "Instructions" : "Prompt")
            } footer: {
                Text(goal ? "Every step thread gets these, plus the goal, the latest readings and the journal."
                     : form.kind != .manual && form.thread != nil ? "Each run sends this prompt to the chosen thread." : "Each run starts a new thread with this prompt.")
            }
            Section {
                if automation == nil, store.editableHosts.count > 1 {
                    Picker("Host", selection: Binding(get: { target?.id ?? UUID() }, set: { chosenHost = $0; draft.cwd = "" })) {
                        ForEach(store.editableHosts) { host in Text(host.name).tag(host.id) }
                    }
                }
                if folders.isEmpty {
                    Text("\(target?.name ?? "The host") has no spaces yet. Add one from New thread.")
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                } else {
                    Picker("Folder", selection: $draft.cwd) {
                        if draft.cwd.isEmpty { Text("Choose…").tag("") }
                        ForEach(folders, id: \.path) { folder in
                            Text(folder.name).tag(folder.path)
                        }
                    }
                }
            } header: {
                Text("Where it runs")
            } footer: {
                if !draft.cwd.isEmpty { Text(draft.cwd).font(.sh(.mono)) }
            }
            // A Goal loop's trigger, limits and pins are its pages'.
            if triggers, !goal {
                AutomationTriggerSections(form: $form, check: check, scheduleNote: scheduleNote, hostName: target?.name ?? "The host",
                                          threads: AutomationThreads.of(target?.state ?? ShepherdState(), current: form.thread),
                                          models: models)
            }
            let manual = !triggers || form.kind == .manual
            Section {
                HStack {
                    Text(manual ? "Starts with Shepherd" : "On").font(.sh(.ui))
                        .accessibilityHidden(true)
                    Spacer(minLength: SH.Space.m)
                    SHAutomationSwitch(manual ? "Starts with Shepherd" : "On", isOn: draft.enabled) { draft.enabled = $0 }
                }
            } footer: {
                Text(manual ? "On: \(target?.name ?? "the host") starts a run each time Shepherd launches there. Run now starts one any time."
                     : "On: its trigger starts runs. Off: nothing fires until you turn it on. Run now starts one any time.")
            }
            if let error = error ?? (goal ? loop.error : nil) {
                Section {
                    Text(error).font(.sh(.caption)).foregroundStyle(Color.sh.failed)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.sh.bgWindow)
        .environment(\.retryModelListing, retryModels)
        .navigationTitle(automation == nil ? "New loop" : "Edit loop")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { navigator.dismissPresented() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    SHBusyLabel("Saving…")
                } else {
                    Button(automation == nil ? "Create" : "Save") { save(host: target?.id, store: store, goal: goal) }
                        .disabled(!canSave)
                }
            }
        }
        .navigationDestination(for: LoopEditorPage.self) { page in
            LoopEditorPageView(page: page, loop: $loop, form: $form,
                               context: LoopEditorContext(check: check, scheduleNote: scheduleNote, hostName: target?.name ?? "The host",
                                                          models: models, servers: servers))
                .environment(\.retryModelListing, retryModels)
        }
        .navigationDestination(item: $page) { page in
            LoopEditorPageView(page: page, loop: $loop, form: $form,
                               context: LoopEditorContext(check: check, scheduleNote: scheduleNote, hostName: target?.name ?? "The host",
                                                          models: models, servers: servers))
                .environment(\.retryModelListing, retryModels)
        }
        .onChange(of: store.editorPage, initial: true) {
            guard let next = store.editorPage else { return }
            page = next
            store.editorPage = nil
        }
        .onAppear { load(store) }
        .onChange(of: store.model) { load(store) }
        .onChange(of: form, initial: true) { recheck(zone, hostName: target?.name ?? "The host") }
        .onChange(of: zone) { recheck(zone, hostName: target?.name ?? "The host") }
        .task(id: target?.modelCatalogID) {
            models = target.flatMap { ComposerStates.shared.known[$0.id] } ?? ModelListing(models: [], defaultModel: nil)
            guard triggers || loops, let target, let listing = await ComposerStates.shared.listing(for: target),
                  !Task.isCancelled else { return }
            models = listing
        }
        .task(id: loops ? target?.id : nil) {
            // A loop names the host's MCP servers; a host that can't list them takes names typed in.
            guard loops, let target, target.supports(RemoteProtocol.hostInventoryCapability), let client = target.connectedClient,
                  case .mcp(let inventory)? = try? await client.hostInventory(.mcp) else { return }
            servers = inventory.servers
        }
    }

    private func recheck(_ zone: AutomationHostZone, hostName: String) {
        check = form.check(calendar: zone.calendar)
        scheduleNote = check.next.map { zone.footnote(next: $0, hostName: hostName) }
    }

    /// An edit waits for its automation to reach the store (the form may open before the host's
    /// state does); a new one starts at its name.
    private func load(_ store: AutomationsStore) {
        guard !loaded else { return }
        if let host, let automation {
            guard let row = store.model.row(AutomationKey(host: host, automation: automation)) else { return }
            draft = RemoteAutomationDraft(name: row.name, prompt: row.prompt, cwd: row.cwd, enabled: row.enabled)
            form = AutomationTriggerForm(row.settings)
            loop = LoopSpecForm(store.saved(AutomationKey(host: host, automation: automation))?.loop)
        } else {
            focused = .name
        }
        loaded = true
    }

    /// A built-in fills the definition, its name, prompt and trigger; Blank starts an empty Goal loop.
    private func start(_ builtIn: LoopTemplate?) {
        guard let builtIn else {
            template = "blank"
            loop = LoopSpecForm()
            loop.kind = .goal
            return
        }
        template = builtIn.id
        loop.apply(builtIn)
        draft.name = builtIn.name
        draft.prompt = builtIn.prompt
        var settings = form.settings
        settings.trigger = builtIn.trigger
        form = AutomationTriggerForm(settings)
    }

    private func save(host: UUID?, store: AutomationsStore, goal: Bool) {
        guard let host, !saving else { return }
        saving = true
        error = nil
        let key = AutomationKey(host: host, automation: automation ?? newID)
        let route = MobileRoute.automations(.edit(host: self.host, automation: automation))
        var draft = draft
        // Only a host that takes triggers gets settings: an older one would drop them silently.
        draft.settings = store.supportsTriggers(host) ? form.settings : nil
        if goal {
            // A Goal loop's steps are new threads, never an existing one.
            draft.settings?.destination = .newThread
            draft.loop = try? loop.spec()
        }
        Task {
            do {
                try await store.save(key, draft: draft, creating: automation == nil)
                // Cancel may have closed the form while the host answered; close only this one.
                if navigator.presented?.route == route { navigator.dismissPresented() }
            } catch {
                self.error = AutomationsModel.failureText(automation == nil ? .create(draft: draft) : .update(draft: draft), error)
            }
            saving = false
        }
    }
}

/// The folders an automation can run in: the host's spaces, plus its current folder when that
/// is none of them.
enum AutomationFolders {
    struct Folder: Equatable {
        let name: String
        let path: String
    }

    static func of(_ spaces: [Space], current: String) -> [Folder] {
        var folders = spaces.filter { !$0.hidden }.map { Folder(name: $0.name, path: $0.path) }
        if !current.isEmpty, !folders.contains(where: { $0.path == current }) {
            folders.append(Folder(name: (current as NSString).lastPathComponent, path: current))
        }
        return folders
    }

    /// A name, a prompt and a folder: what the host needs.
    static func ready(_ draft: RemoteAutomationDraft) -> Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !draft.cwd.isEmpty
    }
}
