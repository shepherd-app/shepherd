import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// The background tasks of a thread above its composer, on every platform. It reads the store's tasks itself, so a task that
/// starts or ends redraws this and not the composer around it.
public struct BackgroundTaskTray: View {
    let store: NativeThreadStore
    let size: SHSubagentTraySize
    let enabled: Bool
    /// The most the rows take before they scroll inside; nil gives a long list the Mac's five rows.
    let rowsMaxHeight: CGFloat?
    @State private var collapsed: Bool
    @State private var open: String?
    @State private var output: SHBackgroundTaskOutput
    @State private var full = ""
    @State private var height: CGFloat = 0

    /// `enabled` is whether the thread is on screen and takes commands. `open` and `output` seed an open row (previews).
    public init(store: NativeThreadStore, size: SHSubagentTraySize, enabled: Bool, rowsMaxHeight: CGFloat? = nil,
                open: String? = nil, output: SHBackgroundTaskOutput = .loading) {
        self.store = store
        self.size = size
        self.enabled = enabled
        self.rowsMaxHeight = rowsMaxHeight
        _collapsed = State(initialValue: false)
        _open = State(initialValue: open)
        _output = State(initialValue: output)
    }

    /// How often an open row of a running task reads its output again.
    static let refresh: Duration = .seconds(2)

    private struct Reading: Equatable {
        var id: String?
        var state: NativeBackgroundTask.State?
    }

    public var body: some View {
        let tasks = store.backgroundTasks
        if !tasks.isEmpty {
            let words = NativeBackgroundTray(tasks)
            SHBackgroundTaskTray(title: words.title, tally: words.tally, size: size, collapsed: collapsed,
                                 onToggle: { withSHAnimation(.disclosure) { collapsed.toggle() } }) {
                fitted(tasks) {
                    VStack(spacing: 0) { ForEach(tasks) { row($0) } }
                }
            }
            .task(id: reading(tasks)) { await read(reading(store.backgroundTasks)) }
        }
    }

    private func reading(_ tasks: [NativeBackgroundTask]) -> Reading {
        guard enabled, !collapsed, let task = tasks.first(where: { $0.id == open }), task.hasOutput else { return Reading() }
        return Reading(id: task.id, state: task.state)
    }

    private func read(_ reading: Reading) async {
        guard let id = reading.id else { return }
        while !Task.isCancelled {
            let value = await store.backgroundOutput(id)
            guard !Task.isCancelled, open == id else { return }
            if let value {
                full = value.text
                let lines = value.text.isEmpty ? [] : value.text.components(separatedBy: "\n")
                if output != .lines(lines) { output = .lines(lines) }
            } else if case .lines = output {
                // What was read stays: a host that is briefly away has not lost it.
            } else {
                output = .unavailable
            }
            guard reading.state == .running else { return }
            try? await Task.sleep(for: Self.refresh)
        }
    }

    private func row(_ task: NativeBackgroundTask) -> some View {
        let stop: (() -> Void)? = enabled && task.state == .running && store.supportedActions.contains("backgroundTasks")
            ? { Task { await store.stopBackgroundTask(task.id) } } : nil
        return SHBackgroundTaskRow(SHBackgroundTaskValue(task), size: size, output: open == task.id ? output : nil, onToggle: { toggle(task.id) }, onStop: stop)
            .contextMenu {
                if open == task.id, !full.isEmpty { Button("Copy Output") { copyToClipboard(full) } }
                if let detail = task.detail { Button("Copy Command") { copyToClipboard(detail) } }
                if let stop { Button("Stop", role: .destructive, action: stop) }
            }
    }

    private func toggle(_ id: String) {
        withSHAnimation(.disclosure) {
            output = .loading
            full = ""
            open = open == id ? nil : id
        }
    }

    @ViewBuilder private func fitted(_ tasks: [NativeBackgroundTask], @ViewBuilder content: () -> some View) -> some View {
        let row = SHBackgroundTrayMetrics.rowHeight(size)
        let most = rowsMaxHeight ?? CGFloat(SHBackgroundTrayMetrics.visibleRows) * row
        if rowsMaxHeight == nil, tasks.count <= SHBackgroundTrayMetrics.visibleRows {
            content()
        } else {
            ScrollView {
                content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(height > 0 ? height : CGFloat(tasks.count) * row, most))
        }
    }
}

extension SHBackgroundTaskValue {
    public init(_ task: NativeBackgroundTask) {
        let state: State = switch task.state {
        case .running: .running
        case .done: .done
        case .failed: .failed
        case .stopped: .stopped
        }
        self.init(id: task.id, title: task.title, detail: task.detail, state: state, since: Date(timeIntervalSince1970: task.startedAt / 1000),
                  until: task.endedAt.map { Date(timeIntervalSince1970: $0 / 1000) }, hasOutput: task.hasOutput)
    }
}
