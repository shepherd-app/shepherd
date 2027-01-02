import Testing
import ShepherdRemote

@Suite struct UsagePageLayoutTests {
    /// iPhone Duo's column beside the sidebar: four tiles and the harness table cut their words off there.
    @Test func aDuoColumnBesideTheSidebarStacksItsTablesAndPairsItsTiles() {
        let layout = UsagePageLayout(width: 500)
        #expect(layout.tileColumns == 2)
        #expect(!layout.harnessTable)
        #expect(!layout.pairsTables)
    }

    @Test func aFullWidthPageDrawsTheMacsLayout() {
        let layout = UsagePageLayout(width: 860)
        #expect(layout.tileColumns == 4)
        #expect(layout.harnessTable)
        #expect(layout.pairsTables)
    }

    @Test func largerTextNeedsMoreRoomForTheSameLayout() {
        #expect(UsagePageLayout(width: 860, textScale: 1.6) == UsagePageLayout(width: 537.5))
        #expect(UsagePageLayout(width: 500, textScale: 2).tileColumns == 1)
    }

    /// Text drawn smaller than the default doesn't crowd more in.
    @Test func smallerTextKeepsTheDefaultLayout() {
        #expect(UsagePageLayout(width: 500, textScale: 0.8) == UsagePageLayout(width: 500))
    }
}
