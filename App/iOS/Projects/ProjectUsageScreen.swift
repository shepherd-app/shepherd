import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What the Project has spent, read on its owner (the Mac pane's Usage tab): the total, each model's part, and each thread's
/// share, largest first, with its helpers under it. A thread's row opens it.
struct ProjectUsageScreen: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @State private var usage: ProjectUsagePresentation?
    @State private var problem: String?

    var body: some View {
        List {
            if let problem {
                Text(problem).font(.sh(.caption)).foregroundStyle(Color.sh.failed)
            } else if let usage {
                Section {
                    VStack(alignment: .leading, spacing: SH.Space.xxs) {
                        Text(usage.total).font(.sh(.title)).foregroundStyle(Color.sh.textPrimary)
                        Text(usage.detail).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    }
                }
                if !usage.models.isEmpty {
                    Section("By model") { ForEach(usage.models) { row($0) } }
                }
                Section("By thread") {
                    if usage.threads.isEmpty {
                        Text("Nothing spent yet.").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    }
                    ForEach(usage.threads) { line in
                        if let task = line.taskID {
                            Button { navigator.open(.projects(.task(ref, task))) } label: { row(line) }
                        } else {
                            row(line)
                        }
                    }
                }
            } else {
                SHBusyLabel("Loading…").frame(maxWidth: .infinity)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.sh.bgWindow)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: projects.host(ref)?.session) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        do {
            let read = try await projects.model.usage(ref)
            usage = ProjectUsagePresentation(read, listed: Set(projects.model.project(ref)?.tasks.map(\.id) ?? []),
                                             names: ModelNames.shared.lookup)
            problem = nil
        } catch {
            problem = LogicalProjectsModel.usageMessage(error)
        }
    }

    private func row(_ line: ProjectUsagePresentation.Line) -> some View {
        HStack(spacing: SH.Space.m) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(line.title).font(.sh(.ui)).foregroundStyle(line.isHelper ? Color.sh.textSecondary : Color.sh.textPrimary).lineLimit(1)
                if let detail = line.detail { Text(detail).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1) }
            }
            .padding(.leading, line.isHelper ? SH.Space.l : 0)
            Spacer(minLength: SH.Space.m)
            Text(line.tokens).font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary)
            Text(line.share).font(.sh(.mono)).foregroundStyle(Color.sh.textTertiary)
        }
        .accessibilityElement(children: .combine)
    }
}
