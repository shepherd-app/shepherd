import SwiftUI

// Goal loops (LoopsList, LoopCycle, LoopJournal): a metric's readings as a line over its target,
// with the loop's merged pull requests marked on it. Plain values in; the caller turns readings
// into points and words the labels.

/// The measures the Loops components share.
public enum SHLoopMetrics {
    /// The big reading beside a goal ("412 ms"): the number, and its unit.
    public static let valueSize: CGFloat = 28
    public static let valueUnitSize: CGFloat = 15
    /// The list card's title and the cycle's heading.
    public static let titleSize: CGFloat = 15
    /// A sparkline in the list card, a chart above a cycle, and the journal's full chart.
    public static let sparklineHeight: CGFloat = 80
    public static let chartHeight: CGFloat = 110
    public static let fullChartHeight: CGFloat = 230
    /// A reading's line, the target's dashes, and a pull request's ring.
    public static let lineWidth: CGFloat = 1.5
    public static let targetDash: [CGFloat] = [3, 3]
    public static let markDiameter: CGFloat = 7
    /// Half the width a mark's label may take, so one near an edge stays inside.
    public static let markLabelRoom: CGFloat = 24
    /// The step strip's bar over each step.
    public static let stepBar: CGFloat = 2
    /// The gap between an option's fact label and its value, and the label's width.
    public static let factLabel: CGFloat = 64
    /// A suggestion's number column.
    public static let numberColumn: CGFloat = 32
    /// A journal row's day column on the Journal tab, and its cycle column beside a cycle.
    public static let dayColumn: CGFloat = 92
    public static let cycleColumn: CGFloat = 92
    /// The pick sheet's option cards: their corner, and the chosen one's ring.
    public static let optionRadius: CGFloat = SH.Radius.l
    public static let optionRing: CGFloat = 2
    /// The radio before an option's title.
    public static let radio: CGFloat = 16
    public static let radioDot: CGFloat = 6
}

/// A reading at `x` (seconds since 1970, or any increasing scale) of value `y`.
public struct LoopChartPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// A merged pull request on the line: "#311" at `x`.
public struct LoopChartMark: Equatable, Sendable {
    public var x: Double
    public var label: String

    public init(x: Double, label: String) {
        self.x = x
        self.label = label
    }
}

/// Where a chart's line, target and marks fall in its rectangle. Pure, so a test can check the
/// mapping without drawing.
public struct LoopChartLayout: Equatable {
    public var line: [CGPoint]
    /// The target's height, nil without one.
    public var target: CGFloat?
    public var marks: [(point: CGPoint, label: String)]
    /// The values at the rectangle's top and bottom, for grid labels.
    public var top: Double
    public var bottom: Double

    public static func == (a: LoopChartLayout, b: LoopChartLayout) -> Bool {
        a.line == b.line && a.target == b.target && a.top == b.top && a.bottom == b.bottom
            && a.marks.map(\.point) == b.marks.map(\.point) && a.marks.map(\.label) == b.marks.map(\.label)
    }

    /// Lays the points and the target into `rect`: higher values higher up, the earliest point at
    /// the left edge and the latest at the right, with a tenth of the range spare above and below.
    public init(points: [LoopChartPoint], target: Double?, marks: [LoopChartMark], in rect: CGRect) {
        let values = points.map(\.y) + (target.map { [$0] } ?? [])
        var low = values.min() ?? 0, high = values.max() ?? 1
        if high - low < .ulpOfOne { low -= 1; high += 1 }
        let pad = (high - low) / 10
        top = high + pad
        bottom = low - pad
        let first = points.map(\.x).min() ?? 0, last = points.map(\.x).max() ?? 1
        let span = max(last - first, .ulpOfOne)
        let (top, bottom) = (top, bottom)
        func y(_ value: Double) -> CGFloat { rect.maxY - CGFloat((value - bottom) / (top - bottom)) * rect.height }
        func x(_ at: Double) -> CGFloat {
            points.count < 2 ? rect.midX : rect.minX + CGFloat((at - first) / span) * rect.width
        }
        line = points.sorted { $0.x < $1.x }.map { CGPoint(x: x($0.x), y: y($0.y)) }
        self.target = target.map(y)
        let sorted = points.sorted { $0.x < $1.x }
        self.marks = marks.compactMap { mark in
            // A mark sits on the line where the nearest reading at or before it is.
            guard let reading = sorted.last(where: { $0.x <= mark.x }) ?? sorted.first,
                  mark.x >= first, mark.x <= last else { return nil }
            return (CGPoint(x: x(mark.x), y: y(reading.y)), mark.label)
        }
    }
}

/// A metric's readings as a line, the target dashed under it, and merged pull requests ringed on
/// the line with their number beneath. `grid` adds the full chart's value lines and labels
/// (LoopJournal); `axis` the dates under it.
public struct LoopMetricChart: View, Equatable {
    let points: [LoopChartPoint]
    let target: Double?
    /// "target 300 ms", or "300" in a sparkline.
    let targetLabel: String?
    let marks: [LoopChartMark]
    let grid: Bool
    let axis: [String]

    public init(points: [LoopChartPoint], target: Double?, targetLabel: String? = nil, marks: [LoopChartMark] = [],
                grid: Bool = false, axis: [String] = []) {
        self.points = points
        self.target = target
        self.targetLabel = targetLabel
        self.marks = marks
        self.grid = grid
        self.axis = axis
    }

    public var body: some View {
        VStack(spacing: SH.Space.s) {
            GeometryReader { proxy in
                let rect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: 0, dy: SH.Space.l)
                let layout = LoopChartLayout(points: points, target: target, marks: marks, in: rect)
                ZStack(alignment: .topLeading) {
                    if grid { gridLines(layout, rect: rect) }
                    if let y = layout.target {
                        Path { path in
                            path.move(to: CGPoint(x: rect.minX, y: y))
                            path.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                        .stroke(Color.sh.textTertiary, style: StrokeStyle(lineWidth: 1, dash: SHLoopMetrics.targetDash))
                        if let targetLabel {
                            Text(targetLabel)
                                .font(.sh(.caption))
                                .foregroundStyle(Color.sh.textTertiary)
                                .fixedSize()
                                .frame(width: rect.width, alignment: .trailing)
                                .position(x: rect.midX, y: y - SH.Space.m)
                        }
                    }
                    Path { path in
                        guard let first = layout.line.first else { return }
                        path.move(to: first)
                        for point in layout.line.dropFirst() { path.addLine(to: point) }
                    }
                    .stroke(Color.sh.textPrimary, style: StrokeStyle(lineWidth: SHLoopMetrics.lineWidth, lineCap: .round, lineJoin: .round))
                    ForEach(Array(layout.marks.enumerated()), id: \.offset) { _, mark in
                        Circle()
                            .fill(Color.sh.bgWindow)
                            .overlay(Circle().stroke(Color.sh.textPrimary, lineWidth: SHLoopMetrics.lineWidth))
                            .frame(width: SHLoopMetrics.markDiameter, height: SHLoopMetrics.markDiameter)
                            .position(mark.point)
                        // A label near an edge keeps inside the chart.
                        let room = SHLoopMetrics.markLabelRoom
                        Text(mark.label)
                            .font(.sh(.caption))
                            .foregroundStyle(Color.sh.textSecondary)
                            .fixedSize()
                            .frame(width: room * 2, alignment: mark.point.x > rect.maxX - room ? .trailing : mark.point.x < rect.minX + room ? .leading : .center)
                            .position(x: min(max(mark.point.x, rect.minX + room), rect.maxX - room), y: mark.point.y + SH.Space.l)
                    }
                }
            }
            if !axis.isEmpty {
                HStack {
                    ForEach(Array(axis.enumerated()), id: \.offset) { index, label in
                        if index > 0 { Spacer(minLength: 0) }
                        Text(label).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private func gridLines(_ layout: LoopChartLayout, rect: CGRect) -> some View {
        let values = Self.gridValues(top: layout.top, bottom: layout.bottom)
        ForEach(values, id: \.self) { value in
            let y = rect.maxY - CGFloat((value - layout.bottom) / (layout.top - layout.bottom)) * rect.height
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            .stroke(Color.sh.lineSubtle, lineWidth: 1)
            Text(Self.label(value))
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .fixedSize()
                .position(x: rect.minX + SH.Space.l, y: y - SH.Space.m)
        }
    }

    /// Round values between `bottom` and `top` for the full chart's lines: two or three of them.
    static func gridValues(top: Double, bottom: Double) -> [Double] {
        let range = top - bottom
        guard range > 0 else { return [] }
        let raw = range / 3
        let magnitude = pow(10, floor(log10(raw)))
        let step = [1.0, 2, 5, 10].map { $0 * magnitude }.first { $0 >= raw } ?? raw
        var value = (bottom / step).rounded(.up) * step
        var values: [Double] = []
        while value < top, values.count < 4 {
            values.append(value)
            value += step
        }
        return values
    }

    private static func label(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    private var accessibilityText: String {
        var parts = ["Chart of \(points.count) readings"]
        if let last = points.max(by: { $0.x < $1.x }) { parts.append("latest \(Self.label(last.y))") }
        if let targetLabel { parts.append(targetLabel) }
        if !marks.isEmpty { parts.append("pull requests " + marks.map(\.label).joined(separator: ", ")) }
        return parts.joined(separator: ", ")
    }
}
