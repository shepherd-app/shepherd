import SwiftUI
import ShepherdUI

/// The thread in iPhone Duo's laptop pose (DuoLaptop, DuoLaptopOpen): an overlay `ArrangementView` with the composer primary and the
/// transcript (or Changes, or the terminal) secondary. Half open, the system puts the transcript above the fold and the composer below it; flat or
/// closed, the composer floats over the transcript's foot as a card. Half open with the keyboard up it floats there too: iOS gives the
/// keyboard the whole lower half, fold included, so only the upper half is left (DuoLaptop draws a shorter keyboard, the composer
/// between it and the fold). The pose is Apple's to lay out: this only says which view is which.
/// It needs the iOS 27.1 SDK and system; elsewhere it is today's thread, the composer under the transcript. Never inside a split view,
/// list or scroll view (HIG): `PadShell` gives the arranged thread the window.
struct ThreadArrangement<Secondary: View, Composer: View>: View {
    @ViewBuilder let secondary: Secondary
    /// The composer, told the height of its part while half open, where that part is all it has; nil flat or stacked.
    @ViewBuilder let composer: (_ room: CGFloat?) -> Composer
    /// The floating card's height, kept clear at the transcript's foot.
    @State private var cardHeight: CGFloat = 0
    /// The height of the composer's part of the arrangement.
    @State private var partHeight: CGFloat = 0

    var body: some View {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            GeometryReader { proxy in
                let folded = proxy.horizontalFold != nil
                ArrangementView {
                    // The composer's own field is the card.
                    composer(folded && partHeight > 0 ? partHeight : nil)
                        .frame(maxWidth: MobileLayout.threadMaxWidth)
                        .padding(.horizontal, MobileLayout.gutter)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            cardHeight = $0
                            ArrangementFit.composer = $0
                        }
                        // At the foot of its part: floating, over the transcript's end (DuoLaptopOpen); half
                        // open, at the foot of the lower half. The part's own height, however tall the composer asks to be.
                        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            partHeight = $0
                            ArrangementFit.room = folded ? $0 : nil
                        }
                } secondary: {
                    secondary.safeAreaPadding(.bottom, folded ? 0 : cardHeight)
                }
                .arrangementViewStyle(.overlay)
            }
        } else {
            stacked
        }
        #else
        stacked
        #endif
    }

    private var stacked: some View {
        secondary.safeAreaInset(edge: .bottom, spacing: 0) { composer(nil).background(Color.sh.bgWindow) }
    }
}

/// The last measures of the arrangement's composer and the part it sits in, for the fixtures to check that it fits.
@MainActor
enum ArrangementFit {
    static var composer: CGFloat = 0
    static var room: CGFloat?
}
