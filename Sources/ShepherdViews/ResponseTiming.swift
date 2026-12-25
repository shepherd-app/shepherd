import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// The thread's live line while nothing moves (ResponseVisibility › A): what the host saw of the
/// request in flight, its clock from the send.
public struct LiveWaitLine: View {
    let wait: NativeLiveWait

    public init(wait: NativeLiveWait) { self.wait = wait }

    public var body: some View {
        SHLiveLine(wait.title, since: wait.since.map { Date(timeIntervalSince1970: $0 / 1000) }, help: wait.help)
    }
}

extension SHResponseTimingModel {
    /// The popover's words from the reply's measured timing (`NativeResponseTimingReport`).
    public init(_ report: NativeResponseTimingReport) {
        self.init(
            source: report.source, total: report.total, totalSeconds: report.totalSeconds, axisEnd: report.axisEnd,
            segments: report.segments.map { segment in
                let tone: Tone = switch segment.phase {
                case .waiting: .waiting
                case .thinking: .thinking
                case .writing: .writing
                case .starting, .responding: .other
                }
                return Segment(label: segment.phase.label, value: segment.text, seconds: segment.seconds, tone: tone)
            },
            marks: report.marks.map { Mark(label: $0.label, value: $0.value, measured: $0.measured) },
            usage: report.usage, note: report.note, totalSubtitle: report.totalSubtitle, marksTitle: report.marksTitle)
    }
}
