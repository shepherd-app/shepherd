import Testing
@testable import ShepherdUI

/// The touch waveform fills every bar with heard levels at any width (iPad, Duo open), not a few bars at the end.
@Suite("Dictation waveform")
struct DictationWaveformTests {
    @Test func everyBarCarriesALevelAtAnyWidth() {
        let levels = (0..<36).map { Float($0 + 1) / 36 }
        for count in [10, 36, 60, 140] {
            let bars = SHDictationWaveform.shown(levels, count: count, still: false)
            #expect(bars.count == count)
            #expect(bars.allSatisfy { $0 > 0 }, "\(count) bars")
            #expect(bars.last == levels.last)
        }
        // Narrower than the history: the newest levels.
        #expect(SHDictationWaveform.shown(levels, count: 4, still: false) == Array(levels.suffix(4)))
        #expect(SHDictationWaveform.shown([], count: 3, still: false) == [0, 0, 0])
    }
}
