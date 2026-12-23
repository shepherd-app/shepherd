import SwiftUI

#Preview("Automation run cards") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            SHListHeader("Running now")
            SHAutomationRunCard("Merge PR #24 after CI", host: "build-01", status: "Running",
                                since: Date().addingTimeInterval(-250)) {}
            SHAutomationRunCard("Triage new Sentry issues", host: "build-01", status: "Asked you", asking: true) {}
        }
        .frame(width: 380)
    }
}

#Preview("Automation detail parts") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            SHAutomationSwitch("Starts with Shepherd", isOn: true, caption: "Runs when Shepherd starts on build-01") { _ in }
            SHRunBars([0.3, 0.32, 0.3, 0.34, 1, 0.3, 0.28, 0.33, 0.3, 0.5, 0.3, 0.29, 0.32, 0.31].enumerated().map { index, height in
                SHRunBars.Bar(id: "\(index)", height: height, state: index == 4 ? .failed : index == 9 ? .attention : .done,
                              label: "run \(index)")
            }, first: "Sep 11 02:00", summary: "interrupted: 1 · asked: 1", last: "Sep 24 02:00")
        }
        .frame(width: 440)
    }
}
