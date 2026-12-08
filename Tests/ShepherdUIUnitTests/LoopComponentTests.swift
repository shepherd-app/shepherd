import CoreGraphics
import Testing
@testable import ShepherdUI

/// The Loops components' pure parts: where a chart puts its readings and target, and which step
/// the strip marks.
@Suite("Loop components")
struct LoopComponentTests {
    static let rect = CGRect(x: 0, y: 10, width: 300, height: 100)

    @Test func theChartMapsReadingsAndTheTargetIntoItsBounds() {
        let points = [LoopChartPoint(x: 0, y: 468), LoopChartPoint(x: 10, y: 430), LoopChartPoint(x: 20, y: 412)]
        let layout = LoopChartLayout(points: points, target: 300, marks: [LoopChartMark(x: 12, label: "#311")], in: Self.rect)
        #expect(layout.line.allSatisfy { Self.rect.insetBy(dx: -0.5, dy: -0.5).contains($0) }, "every reading is inside the chart")
        #expect(layout.line.first?.x == Self.rect.minX && layout.line.last?.x == Self.rect.maxX, "the readings span the width")
        let target = try! #require(layout.target)
        #expect(target > Self.rect.minY && target < Self.rect.maxY, "the target is inside the chart")
        #expect(layout.line.allSatisfy { $0.y < target }, "readings above the target draw above its line")
        #expect(layout.line[0].y < layout.line[2].y, "a higher reading is higher up")
        #expect(layout.marks.map(\.label) == ["#311"])
        #expect(layout.marks.first?.point.y == layout.line[1].y, "a mark sits on the reading before it")
    }

    @Test func aMarkOutsideTheReadingsIsLeftOut() {
        let points = [LoopChartPoint(x: 0, y: 1), LoopChartPoint(x: 10, y: 2)]
        let layout = LoopChartLayout(points: points, target: nil, marks: [LoopChartMark(x: 40, label: "#9")], in: Self.rect)
        #expect(layout.marks.isEmpty && layout.target == nil)
    }

    @Test func theStepsStripMarksExactlyOneCurrentStep() {
        let steps = [LoopStripStep("Suggest", word: "Done, 4m", state: .done), LoopStripStep("Solutions", word: "Working, 2m", state: .current),
                     LoopStripStep("Pick", word: "Waits on you", state: .current, attention: true),
                     LoopStripStep("Build", word: "After your pick", state: .later)]
        #expect(LoopCycleSteps.bars(steps) == [.done, .current, .later, .later])
    }
}
