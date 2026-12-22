import SwiftUI

#Preview("Page header") {
    SHPreviewBoth {
        VStack(spacing: 0) {
            SHPageHeader("Automations") {
                Button("New automation", systemImage: "plus") {}.buttonStyle(.sh(.primary))
            }
            SHPageHeader("Hosts", subtitle: "3 hosts · 1 offline", sidebar: {}) {
                Button("Add host", systemImage: "plus") {}.buttonStyle(.sh(.primary))
            }
        }
        .frame(width: 900)
    }
}

#Preview("Automation detail parts") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            SHPageSectionLabel("Prompt")
            SHPageSectionLabel("Recent runs")
            VStack(spacing: 0) {
                SHAutomationRunLine(started: "Sep 24 02:00", word: "finished", state: .done, duration: "4m", open: {})
                SHAutomationRunLine(started: "Sep 22 02:00", word: "interrupted", state: .failed, duration: "11m")
                SHAutomationRunLine(started: "Sep 21 02:00", word: "stopped", state: nil, duration: "3m")
            }
        }
        .padding(18)
        .frame(width: 360)
    }
}
