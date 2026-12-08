import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The loop editor's pages on the Mac (Settings ▸ Experiments ▸ Loops): what the LoopEditor board's
// rows don't hold inline opens in a popover from its row. An MCP metric's call, an MCP source,
// each step's model and the write policy. The iPhone and iPad push the same pages
// (`LoopEditorPages` there); both read and write `LoopSpecForm`.

/// A row's value that opens its page: the board's popup look, its summary as the title.
struct LoopPageButton<Page: View>: View {
    let title: String
    let label: String
    var mono = false
    @ViewBuilder let page: () -> Page
    @State private var open = false

    var body: some View {
        Button { open = true } label: { SHPopupLabel(title, mono: mono) }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(label)
            .accessibilityValue(title)
            .popover(isPresented: $open, arrowEdge: .bottom) { LoopPagePopover { page() } }
    }
}

/// A page's frame in a popover: the sheet's rows at the page's width.
struct LoopPagePopover<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.vertical, SH.Space.l)
            .frame(width: LoopEditorMetrics.pageWidth)
            .background(Color.sh.bgRaised)
    }
}

/// A page's title over its rows.
struct LoopPageTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.sh(.body, weight: .semibold))
            .foregroundStyle(Color.sh.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, SHDialogMetrics.inset)
            .padding(.bottom, SH.Space.s)
    }
}

/// A page's caption under its rows.
struct LoopPageCaption: View {
    let text: String
    /// What's wrong, in the failed color.
    var failing = false

    init(_ text: String, failing: Bool = false) {
        self.text = text
        self.failing = failing
    }

    var body: some View {
        Text(text)
            .font(.sh(.caption))
            .foregroundStyle(failing ? Color.sh.failed : Color.sh.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Under the rows' controls, as the sheet's captions sit.
            .padding(.leading, SHDialogMetrics.inset + SHDialogMetrics.labelWidth + SH.Space.l)
            .padding(.trailing, SHDialogMetrics.inset)
            .padding(.top, SH.Space.s)
    }
}

/// The server, tool and arguments of an MCP call: the host's servers and their tools when it lists
/// them, else names typed in.
struct LoopMCPCallRows: View {
    @Binding var call: LoopMCPCallForm
    let servers: [HostMCPServer]
    /// A server chosen here joins the loop's.
    let chooseServer: (String) -> Void

    private var tools: [String]? {
        let key = LoopMCPCall.normalized(call.server)
        return servers.first { LoopMCPCall.normalized($0.name) == key }?.toolNames.flatMap { $0.isEmpty ? nil : $0 }
    }

    var body: some View {
        SheetRow("Server") {
            if servers.isEmpty {
                TextField("Server", text: Binding(get: { call.server }, set: { chooseServer($0) }),
                          prompt: Text("tracker").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh(mono: true))
                    .accessibilityLabel("Server")
            } else {
                SHPopupMenu(call.server.isEmpty ? "Choose a server" : call.server, mono: !call.server.isEmpty) {
                    ForEach(servers) { server in Button(server.name) { chooseServer(server.name) } }
                }
                .accessibilityLabel("Server")
            }
        }
        SheetRow("Tool") {
            if let tools {
                SHPopupMenu(call.tool.isEmpty ? "Choose a tool" : call.tool, mono: !call.tool.isEmpty) {
                    ForEach(tools, id: \.self) { tool in Button(tool) { call.tool = tool } }
                }
                .accessibilityLabel("Tool")
            } else {
                TextField("Tool", text: $call.tool, prompt: Text("search_issues").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh(mono: true))
                    .accessibilityLabel("Tool")
            }
        }
        SheetRow("Arguments", alignment: .firstTextBaseline) {
            LoopJSONEditor(text: $call.arguments, label: "Arguments")
        }
    }
}

/// JSON typed in: monospaced, in the sheet's field.
struct LoopJSONEditor: View {
    @Binding var text: String
    let label: String
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .writingToolsBehavior(.disabled)
            .autocorrectionDisabled()
            .focused($focused)
            .font(.sh(.mono))
            .foregroundStyle(Color.sh.textPrimary)
            .scrollContentBackground(.hidden)
            .frame(height: LoopEditorMetrics.argumentsHeight)
            .padding(SH.Space.m)
            .background(Color.sh.bgWindow, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .shBorder(Color.sh.lineStrong, radius: SH.Radius.s)
            .overlay { Color.clear.shFocusRing(focused, radius: SH.Radius.s).allowsHitTesting(false) }
            .accessibilityLabel(label)
    }
}

/// The MCP metric's page: the call and where the number is in its answer.
struct LoopMCPMetricPage: View {
    @Binding var loop: LoopSpecForm
    let servers: [HostMCPServer]

    var body: some View {
        LoopPageTitle("MCP metric")
        LoopMCPCallRows(call: $loop.mcpMetric, servers: servers) { loop.setMetricServer($0) }
        SheetRow("Number at") {
            TextField("Number at", text: $loop.mcpMetric.path, prompt: Text("total").foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.sh(mono: true))
                .accessibilityLabel("Number at")
        }
        LoopPageCaption("The host calls the tool on its own clock, with no model. Number at is a dot path into the answer (data.count); empty takes the last number in it.")
    }
}

/// An MCP source's page: the call, where its items are and what names each, and how often it's
/// polled. Add or Save checks it first; Remove takes it out of the loop.
struct LoopMCPSourcePage: View {
    @Binding var loop: LoopSpecForm
    let index: Int?
    let servers: [HostMCPServer]
    let close: () -> Void
    @State private var draft = LoopMCPSourceForm()
    @State private var loaded = false

    var body: some View {
        LoopPageTitle(index == nil ? "Add an MCP source" : "MCP source")
        LoopMCPCallRows(call: $draft.call, servers: servers) { draft.call.server = $0 }
        LoopPageCaption(LoopMCPSourceForm.argumentsHint)
        SheetRow("Items at") {
            TextField("Items at", text: $draft.items, prompt: Text("messages").foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.sh(mono: true))
                .accessibilityLabel("Items at")
        }
        SheetRow("Each named by") {
            TextField("Each named by", text: $draft.id, prompt: Text("id").foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.sh(mono: true))
                .accessibilityLabel("Each named by")
        }
        SheetRow("Poll") {
            SHPopupMenu(AutomationEditorSheet.intervalTitle(draft.intervalSeconds), minWidth: 0) {
                ForEach(LoopMCPSourceForm.intervals, id: \.self) { seconds in
                    Button(AutomationEditorSheet.intervalTitle(seconds)) { draft.intervalSeconds = seconds }
                }
            }
            .accessibilityLabel("Poll")
        }
        LoopPageCaption(draft.error ?? "Each item it hasn't seen lands in the loop's inbox as data. Items at and Each named by are dot paths; empty Items at takes the answer's first list.", failing: draft.error != nil)
        HStack(spacing: SH.Space.m) {
            if let index {
                Button("Remove", role: .destructive) {
                    loop.removeSignal(at: index)
                    close()
                }
                .buttonStyle(.sh(.ghost))
            }
            Spacer()
            Button("Cancel", action: close).buttonStyle(.sh(.ghost)).keyboardShortcut(.cancelAction)
            Button(index == nil ? "Add source" : "Save") {
                if (try? loop.saveSource(draft, at: index)) != nil { close() }
            }
            .buttonStyle(.sh(.primary))
            .keyboardShortcut(.defaultAction)
            .disabled(draft.error != nil)
        }
        .padding(.horizontal, SHDialogMetrics.inset)
        .padding(.top, SH.Space.l)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let index, case .mcp(let source)? = loop.signals.indices.contains(index) ? loop.signals[index] : nil {
                draft = LoopMCPSourceForm(source)
            }
        }
    }
}

/// Each step's model and thinking over the loop's own (a cheap triage model for Suggest, say).
struct LoopStepModelsPage: View {
    @Binding var loop: LoopSpecForm
    let models: [String]

    var body: some View {
        LoopPageTitle("Step models")
        ForEach(LoopSpecForm.modelSteps, id: \.self) { step in
            let own = loop.stepModel(step)
            SheetRow(LoopWords.title(step)) {
                HStack(spacing: SH.Space.m) {
                    SHPopupMenu(own?.model ?? "The loop's model", mono: own?.model != nil, minWidth: 0) {
                        Button("The loop's model") { loop.setStepModel(step, model: nil, thinking: own?.thinking) }
                        if !models.isEmpty { Divider() }
                        ForEach(models, id: \.self) { model in
                            Button(model) { loop.setStepModel(step, model: model, thinking: own?.thinking) }
                        }
                    }
                    .accessibilityLabel("\(LoopWords.title(step)) model")
                    SHPopupMenu("Thinking: " + (own?.thinking?.title.lowercased() ?? "the loop's"), minWidth: 0) {
                        Button("The loop's") { loop.setStepModel(step, model: own?.model, thinking: nil) }
                        Divider()
                        ForEach(ThinkingLevel.allCases, id: \.self) { level in
                            Button(level.title) { loop.setStepModel(step, model: own?.model, thinking: level) }
                        }
                    }
                    .accessibilityLabel("\(LoopWords.title(step)) thinking")
                }
            }
        }
        LoopPageCaption("A step without its own model runs on the loop's: Model under Where it runs, else the host's default.")
    }
}

/// Where the loop's write tools may run, and which tools count as writes.
struct LoopWritesPage: View {
    @Binding var loop: LoopSpecForm
    @State private var pattern = ""
    @State private var problem: String?

    var body: some View {
        LoopPageTitle("Writes")
        SheetRow("In") {
            HStack(spacing: SH.Space.l) {
                ForEach(LoopSpecForm.writeSteps, id: \.self) { step in
                    Toggle(LoopWords.title(step), isOn: Binding(get: { loop.writes(in: step) }, set: { loop.setWrites($0, in: step) }))
                        .toggleStyle(.shCheckbox)
                        .font(.sh(.ui))
                        // Writes come after Pick: a step before it can lose writes here, never gain them.
                        .disabled(!LoopSpecForm.canAllowWrites(step) && !loop.writes(in: step))
                }
            }
        }
        LoopPageCaption("Writes wait for Pick: only Build and Reflect can be given them. Reads run in every step.")
        SheetRow("Tools", alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                if !loop.writes.tools.isEmpty {
                    SHFlowLayout(spacing: SH.Space.m, lineSpacing: SH.Space.s) {
                        ForEach(loop.writes.tools, id: \.self) { tool in
                            LoopChip(title: tool, mono: true) { loop.writes.tools.removeAll { $0 == tool } }
                        }
                    }
                }
                HStack(spacing: SH.Space.m) {
                    TextField("Write tool", text: $pattern, prompt: Text("tracker/update_*").foregroundStyle(Color.sh.textTertiary))
                        .textFieldStyle(.sh(mono: true, error: problem != nil))
                        .onSubmit(add)
                        .accessibilityLabel("Write tool")
                    Button("Add", action: add)
                        .buttonStyle(.sh(.ghost, size: .s))
                        .disabled(pattern.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        LoopPageCaption(problem ?? "server/tool, * for any run of letters. With none listed, every tool its server doesn't mark read-only is a write.", failing: problem != nil)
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

/// A removable chip: its words, and an x that takes it out.
struct LoopChip: View {
    let title: String
    var mono = false
    let remove: () -> Void

    var body: some View {
        HStack(spacing: SH.Space.s) {
            Text(title).font(mono ? .sh(.mono) : .sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary)
            Button(action: remove) {
                Image(systemName: "xmark").font(.sh(.micro)).foregroundStyle(Color.sh.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.horizontal, SH.Space.l)
        .padding(.vertical, SH.Space.s)
        .background(Color.sh.bgSelected, in: Capsule())
        .accessibilityElement(children: .contain)
    }
}
