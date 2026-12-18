import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// The visible list can be filtered or split across initiatives. Reorder the complete host queue,
/// never just its visible subset, and don't imply a drag can override another priority.
struct PendingAssignments {
    let items: [OrchestratorScheduleItem]
    private let indices: [AssignmentID: Int]

    init(_ schedule: [OrchestratorScheduleItem]) {
        items = schedule.filter { $0.position != nil }
        indices = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: min)
    }

    func move(_ source: AssignmentID, to target: AssignmentID) -> OrchestratorScheduleAction? {
        guard let from = indices[source], let to = indices[target], from != to,
              items[from].priority == items[to].priority else { return nil }
        var order = items.map(\.id)
        order.remove(at: from)
        order.insert(source, at: to)
        return .reorder(assignmentIDs: order)
    }

    func destinations(for id: AssignmentID) -> (first: AssignmentID?, down: AssignmentID?) {
        guard let i = indices[id] else { return (nil, nil) }
        let first = items.first { $0.priority == items[i].priority }?.id
        let down = i + 1 < items.count && items[i + 1].priority == items[i].priority ? items[i + 1].id : nil
        return (first == id ? nil : first, down)
    }
}

extension OrchestratorClient {
    // A drop or menu action can run after the user has changed leads or received
    // another queue. Don't apply the old gesture to a newly selected team.
    @discardableResult
    func schedule(_ action: OrchestratorScheduleAction, displayed team: OrchestratorResult) async -> Bool {
        guard let lead = team.leads.first, !lead.stopped, selected == lead.id,
              thread?.leads.first?.revision == lead.revision else { return false }
        return await schedule(action)
    }
}

public struct OrchestratorScheduleHeader: View {
    let client: OrchestratorClient

    public init(client: OrchestratorClient) { self.client = client }

    public var body: some View {
        if client.supportsScheduler, let team = client.thread, team.schedule != nil {
            HStack {
                Text("Schedule").font(.sh(.ui, weight: .medium))
                Spacer(minLength: SH.Space.m)
                Button("Dispatch eligible") { Task { await client.schedule(.dispatch, displayed: team) } }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.sh.running)
                    .disabled(team.leads.first?.stopped == true || team.schedule?.contains(where: { $0.position != nil }) != true)
            }
            .font(.sh(.ui))
            .padding(.vertical, SH.Space.s)
        }
    }
}

public struct OrchestratorScheduledRow<Content: View>: View {
    let client: OrchestratorClient
    let id: AssignmentID
    let open: () -> Void
    let content: Content

    public init(client: OrchestratorClient, id: AssignmentID, open: @escaping () -> Void,
                @ViewBuilder content: (@escaping () -> Void) -> Content) {
        self.client = client
        self.id = id
        self.open = open
        self.content = content(open)
    }

    public var body: some View {
        if client.supportsScheduler, let team = client.thread, let lead = team.leads.first, !lead.stopped,
           let schedule = team.schedule, let item = schedule.first(where: { $0.id == id && $0.position != nil }) {
            let queue = PendingAssignments(schedule)
            let prefix = "shepherd-queue:\(lead.id.rawValue):\(lead.revision):"
            HStack(spacing: SH.Space.s) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(Color.sh.textSecondary)
                    .draggable(prefix + id.rawValue)
                    .accessibilityHidden(true)
                content
                OrchestratorActions(client: client, item: item, team: team, queue: queue, open: open)
            }
            .dropDestination(for: String.self) { items, _ in
                guard items.count == 1, let payload = items.first, payload.hasPrefix(prefix),
                      let action = queue.move(.init(rawValue: String(payload.dropFirst(prefix.count))), to: id) else { return false }
                Task { await client.schedule(action, displayed: team) }
                return true
            }
        } else {
            content
        }
    }
}

private struct OrchestratorActions: View {
    let client: OrchestratorClient
    let item: OrchestratorScheduleItem
    let team: OrchestratorResult
    let queue: PendingAssignments
    let open: () -> Void

    var body: some View {
        let id = item.id
        let destinations = queue.destinations(for: id)
        let title = team.assignments.first { $0.id == id }?.title ?? "Assignment"
        Menu {
            Button("Open Conversation", action: open)
            Divider()
            if let first = destinations.first {
                Button("Move to Top") { if let action = queue.move(id, to: first) { submit(action) } }
            }
            if let down = destinations.down {
                Button("Move Down") { if let action = queue.move(id, to: down) { submit(action) } }
            }
            Menu("Priority: \(item.priority)") {
                Button("Raise Priority") { submit(.priority(assignmentID: id, value: item.priority + 1)) }
                    .disabled(item.priority >= 100)
                Button("Normal") { submit(.priority(assignmentID: id, value: 0)) }
                Button("Lower Priority") { submit(.priority(assignmentID: id, value: item.priority - 1)) }
                    .disabled(item.priority <= -100)
            }
            if item.paused {
                Button("Resume Assignment") { submit(.resume(assignmentID: id)) }
            } else {
                Button("Pause Assignment") { submit(.pause(assignmentID: id)) }
            }
            let others = team.assignments.filter { $0.id != id }
            if !others.isEmpty {
                Menu("Dependencies") {
                    ForEach(others) { work in
                        Toggle(work.title, isOn: Binding(get: { item.dependencies.contains(work.id) }, set: { on in
                            var ids = item.dependencies.filter { $0 != work.id }
                            if on { ids.append(work.id) }
                            submit(.dependencies(assignmentID: id, requires: ids))
                        }))
                    }
                }
            }
            if !item.blockers.isEmpty {
                Divider()
                Text(item.blockers.joined(separator: "\n"))
            }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: SH.Space.xxl, minHeight: SH.Space.xxl)
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Schedule \(title)")
        .accessibilityValue(item.blockers.joined(separator: ". "))
    }

    private func submit(_ action: OrchestratorScheduleAction) {
        Task { await client.schedule(action, displayed: team) }
    }
}
