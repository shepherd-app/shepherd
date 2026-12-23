import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// A recorded goal condition or check is a quiet break in the conversation, not tool output.
public struct GoalRecordLine: View {
    let record: NativeGoalRecord

    public init(text: String) { record = NativeGoalRecord(text) }

    public var body: some View {
        // The goal the user set reads as their sent message; checks and outcomes stay quiet dividers.
        if let submitted = record.submitted { SHSentGoal(submitted) } else { divider }
    }

    private var divider: some View {
        VStack(spacing: SH.Space.s) {
            HStack(spacing: SH.Space.m) {
                SHHairline().frame(minWidth: SH.Space.l)
                Text(record.line).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .multilineTextAlignment(.center)
                    .lineLimit(record.isClosing ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .layoutPriority(1)
                SHHairline().frame(minWidth: SH.Space.l)
            }
            if let evidence = record.evidence {
                DisclosureGroup {
                    Text(evidence).font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                } label: {
                    if record.showsDetails { Text("Details") } else { Text("Evidence") }
                }
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .tint(Color.sh.textSecondary)
            }
        }
        .padding(.vertical, SH.Space.xs)
    }
}
