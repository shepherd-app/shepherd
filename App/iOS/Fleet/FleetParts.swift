import SwiftUI
import ShepherdCore
import ShepherdRemote
import ShepherdUI

// The pieces the Fleet screens share: tone colors, a gauge, a Mac's dot, and the Dispatches card.

extension FleetTone {
    /// The color of words in this tone.
    @MainActor var textColor: Color {
        let sh = Color.sh
        return switch self {
        case .primary: sh.textPrimary
        case .secondary: sh.textSecondary
        case .tertiary: sh.textTertiary
        case .good: sh.done
        case .warn: sh.lanternText
        case .bad: sh.failed
        case .active: sh.running
        }
    }

    /// The color of a gauge, a dot, or a room word in this tone.
    @MainActor var fillColor: Color {
        let sh = Color.sh
        return switch self {
        case .primary, .secondary, .tertiary: sh.textTertiary
        case .good: sh.done
        case .warn: sh.lantern
        case .bad: sh.failed
        case .active: sh.running
        }
    }
}

extension FleetMacCard {
    /// The room word's color: Asleep is quiet whatever the last reading said.
    @MainActor var roomColor: Color { status == .asleep ? Color.sh.textTertiary : Color.sh.textSecondary }
}

/// A Mac's dot: the color of its room.
struct FleetDot: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: MobileLayout.statusDot, height: MobileLayout.statusDot).accessibilityHidden(true)
    }
}

/// "Next goes to Mac mini", the name in `textPrimary`; the page's own summary while no Mac counts.
struct FleetSubtitle: View {
    let page: FleetPage

    var body: some View {
        let sh = Color.sh
        Group {
            if let next = page.nextGoesTo {
                Text("Next goes to \(Text(next).fontWeight(.semibold).foregroundStyle(sh.textPrimary))")
            } else {
                Text(page.summary)
            }
        }
        .font(.shSans(MobileLayout.settingsCaptionSize))
        .foregroundStyle(sh.textSecondary)
        .padding(.horizontal, SH.Space.xs)
    }
}
