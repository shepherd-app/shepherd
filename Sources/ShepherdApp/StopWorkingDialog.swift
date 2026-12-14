import SwiftUI
import ShepherdRemote
import ShepherdUI

/// Asks before Stop all working threads stops them: the count in the title, the hosts they run
/// on, the first few by name, and — unticked by default — whether a Project's workers and
/// coordinators join its ordinary threads. A host too old to ask is refused by name here,
/// never sent requests it cannot answer.
struct StopWorkingDialog: View {
    let request: ShepherdViewModel.StopAllRequest
    let hostName: (UUID) -> String?
    let stop: ([StopAllWorking.Target]) -> Void
    let cancel: () -> Void

    /// Longer lists end in "and n more".
    static let listLimit = 5

    @State private var includeProjects = false

    private var targets: [StopAllWorking.Target] {
        includeProjects ? request.withProjects : request.threads
    }

    private var showsProjectCheckbox: Bool {
        request.withProjects.count != request.threads.count
    }

    var body: some View {
        DialogSheet(title: StopAllWorking.confirmTitle(count: targets.count), subtitle: StopAllWorking.confirmMessage,
                    actions: [
                        DialogAction("Cancel", kind: .cancel, action: cancel),
                        DialogAction(StopAllWorking.confirmButton, kind: .destructive,
                                     isEnabled: !targets.isEmpty, action: { stop(targets) }),
                    ]) {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                if let hostsLine = StopAllWorking.hostsLine(targets, hostName: hostName) {
                    Text("Hosts — \(hostsLine)")
                        .shText(.caption)
                }
                if targets.isEmpty, !request.withProjects.isEmpty {
                    Text("Only Project threads are working. Tick the box to include them.")
                        .shText(.caption)
                }
                if showsProjectCheckbox {
                    Toggle("Include Project workers and coordinators", isOn: $includeProjects)
                        .font(.sh(.ui))
                        .foregroundStyle(Color.sh.textPrimary)
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(targets.prefix(Self.listLimit), id: \.self) { target in
                        HStack(spacing: SH.Space.m) {
                            SHStatusDot(.running)
                            Text(target.kind.suffix.map { "\(target.name) · \($0)" } ?? target.name)
                                .font(.sh(.ui))
                                .foregroundStyle(Color.sh.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(minHeight: SH.Height.rowCompact)
                        .accessibilityElement(children: .combine)
                    }
                    if targets.count > Self.listLimit {
                        Text("and \(targets.count - Self.listLimit) more")
                            .shText(.caption)
                            .foregroundStyle(Color.sh.textTertiary)
                            .frame(minHeight: SH.Height.rowCompact)
                    }
                }
                if !request.refusedHosts.isEmpty {
                    Text("Can't be stopped from here: \(request.refusedHosts.joined(separator: ", ")). Update Shepherd on that Mac to stop its threads.")
                        .shText(.caption)
                        .foregroundStyle(Color.sh.textTertiary)
                }
            }
            .padding(.horizontal, SHDialogMetrics.inset)
        }
    }
}
