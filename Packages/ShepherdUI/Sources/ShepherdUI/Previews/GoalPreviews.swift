import SwiftUI

private let shPreviewGoalText = "Move the ledger service from REST to gRPC, keep every existing test passing, and open a draft PR."

private func shPreviewChip(_ state: SHGoalState, size: SHGoalSize = .desktop) -> SHGoalChip {
    switch state {
    case .ready: SHGoalChip(state: .ready, time: "", size: size) {}
    case .working, .checking: SHGoalChip(state: state, time: "6m 40s", size: size) {}
    case .resting: SHGoalChip(state: .resting, time: "6m 40s", size: size, wakesAt: Date().addingTimeInterval(12 * 60)) {}
    case .paused: SHGoalChip(state: .paused, time: "6m 40s", size: size) {}
    case .needsYou: SHGoalChip(state: .needsYou, time: "", note: "24h limit reached", size: size) {}
    case .met: SHGoalChip(state: .met, time: "2h 14m", size: size) {}
    }
}

#Preview("Goal · chip states") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.l) {
            ForEach(SHGoalState.allCases, id: \.self) { shPreviewChip($0) }
            SHGoalStatusText(time: "6m 40s")
        }
        .frame(width: 620)
        .environment(\.shMotionPaused, true)
    }
}

#Preview("Goal · panel") {
    SHPreviewBoth {
        HStack(alignment: .top, spacing: SH.Space.xl) {
            SHGoalPanel(state: .resting, status: "Resting, wakes in 12m", text: shPreviewGoalText,
                        note: "Waiting for CI on #482", detail: "1h 6m worked · 412k tokens · 22h 31m left",
                        pause: {}, resume: {}, turnOff: {})
            SHGoalPanel(state: .ready, status: "Ready", text: "", pause: {}, resume: {}, turnOff: {})
        }
        .environment(\.shMotionPaused, true)
    }
}

#Preview("Goal · touch") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.l) {
            shPreviewChip(.working, size: .touch)
            shPreviewChip(.needsYou, size: .touch)
            SHGoalPanel(state: .needsYou, status: "Needs you", text: shPreviewGoalText, note: "24h limit reached",
                        detail: "24h 0m worked · 1.6M tokens", size: .touch, pause: {}, resume: {}, turnOff: {})
        }
        .frame(width: 390)
        .environment(\.shMotionPaused, true)
    }
}
