import AppKit
import SwiftUI
import Testing
@testable import ShepherdUI

/// The palette, type ramp, scales, and `AgentState`. Text scale and density live on the shared
/// `ThemeStore`, so the suite is serialized and restores the defaults.
@Suite("Shepherd Design tokens", .serialized)
@MainActor
struct TokenTests {
    private func resolved(_ color: Color, dark: Bool) -> HexColor {
        var components = (0.0, 0.0, 0.0, 0.0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let ns = NSColor(color).usingColorSpace(.sRGB)!
            components = (ns.redComponent, ns.greenComponent, ns.blueComponent, ns.alphaComponent)
        }
        return HexColor(red: components.0, green: components.1, blue: components.2, alpha: components.3)
    }

    private func close(_ a: HexColor, _ b: HexColor) -> Bool {
        abs(a.red - b.red) < 0.002 && abs(a.green - b.green) < 0.002 && abs(a.blue - b.blue) < 0.002 && abs(a.alpha - b.alpha) < 0.002
    }

    /// Each palette color follows the appearance it is drawn in.
    @Test(arguments: ["bgWindow", "lantern", "textSecondary", "bgSelected", "failedTint"])
    func paletteColorsResolveToTheThemeInEachAppearance(_ name: String) throws {
        let pairs: [String: (KeyPath<SHPalette, Color>, KeyPath<ThemeColors, String>)] = [
            "bgWindow": (\.bgWindow, \.bgWindow), "lantern": (\.lantern, \.lantern),
            "textSecondary": (\.textSecondary, \.textSecondary), "bgSelected": (\.bgSelected, \.bgSelected),
            "failedTint": (\.failedTint, \.failedTint),
        ]
        let (token, role) = try #require(pairs[name])
        let palette = SHPalette(.shepherdDesign)
        #expect(close(resolved(palette[keyPath: token], dark: true), HexColor(ThemeDefinition.shepherdDesign.dark.colors[keyPath: role])!))
        #expect(close(resolved(palette[keyPath: token], dark: false), HexColor(ThemeDefinition.shepherdDesign.light.colors[keyPath: role])!))
    }

    @Test func syntaxColorsResolveToTheThemesSyntaxRoles() {
        let palette = SHPalette(.shepherdDesign)
        #expect(close(resolved(palette.synKeyword, dark: true), HexColor(ThemeDefinition.shepherdDesign.dark.syntax.keyword)!))
        #expect(close(resolved(palette.synString, dark: false), HexColor(ThemeDefinition.shepherdDesign.light.syntax.string)!))
    }

    /// The command palette sits over a scrim: black, and translucent so the window still shows through.
    @Test(arguments: [false, true])
    func theScrimIsTranslucentBlack(dark: Bool) {
        let scrim = resolved(SHPalette(.shepherdDesign).scrim, dark: dark)
        #expect(scrim.red == 0 && scrim.green == 0 && scrim.blue == 0)
        #expect(scrim.alpha > 0 && scrim.alpha < 1)
    }

    /// The theme is resolved once: reads share one palette until another theme is selected.
    @Test func theStoreResolvesEachThemeOnce() {
        let store = ThemeStore()
        let first = store.palette
        #expect(store.palette === first)
        store.select(.shepherdDesign)
        #expect(store.palette === first, "selecting the same theme keeps the palette")
        var other = ThemeDefinition.shepherdDesign
        other.id = "other"
        other.dark.colors.lantern = "#ff0000"
        store.select(other)
        #expect(store.palette !== first)
        #expect(close(resolved(store.palette.lantern, dark: true), HexColor("#ff0000")!))
    }

    @Test func settingsGlyphsUseEverySuppliedVectorAsset() throws {
        for glyph in SHGlyph.Settings.allCases where glyph.systemSymbolName == nil {
            let svg = try String(contentsOf: #require(glyph.resourceURL), encoding: .utf8)
            #expect(svg.contains("<svg") && svg.contains("stroke="))
            #expect(!svg.contains("<script") && !svg.contains("href="))
        }
    }

    /// A user saw a lumpy, hand-traced gear on Advanced; it is the system `gearshape` the board draws.
    @Test func advancedDrawsTheSystemGear() throws {
        #expect(SHGlyph.Settings.advanced.systemSymbolName == "gearshape")
        #expect(SHGlyph.Settings.advanced.resourceURL == nil)
        // Every glyph drawn from a system symbol names one the system has, and ships no vector asset beside it.
        for glyph in SHGlyph.Settings.allCases {
            guard let symbol = glyph.systemSymbolName else { continue }
            #expect(glyph.resourceURL == nil, "\(glyph)")
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(glyph): \(symbol)")
        }
        #expect(NSImage(systemSymbolName: SHGlyph.hook.symbolName, accessibilityDescription: nil) != nil)
    }

    /// The Mac sets text in the system faces: SF Pro, and SF Mono for anything monospaced.
    @Test func theMacUsesTheSystemFaces() {
        let sans = SHFonts.platform(mono: false, weight: .semibold, size: 13)
        let mono = SHFonts.platform(mono: true, weight: .regular, size: 12)
        #expect(sans.familyName == NSFont.systemFont(ofSize: 13).familyName)
        #expect(sans.fontDescriptor.symbolicTraits.contains(.monoSpace) == false)
        #expect(mono.familyName == NSFont.monospacedSystemFont(ofSize: 12, weight: .regular).familyName)
        #expect(SHFonts.platform(mono: false, weight: .regular, size: 13, italic: true).fontDescriptor.symbolicTraits.contains(.italic))
    }

    /// The ramp keeps its order (display over prose over controls over meta over micro), sets code in the mono face and
    /// prose in the sans, and leaves every line taller than its type.
    @Test func theTypeRampKeepsItsOrder() {
        #expect(SHTextStyle.display.size > SHTextStyle.body.size)
        #expect(SHTextStyle.body.size > SHTextStyle.ui.size)
        #expect(SHTextStyle.ui.size > SHTextStyle.caption.size)
        #expect(SHTextStyle.caption.size > SHTextStyle.micro.size)
        #expect(SHTextStyle.allCases.filter(\.isMonospaced) == [.code, .mono, .micro])
        for style in SHTextStyle.allCases { #expect(style.lineHeight > 1, "\(style)") }
    }

    /// A side transcript (the subagent inspector) sets prose one step under the thread: `.body`
    /// at the `.ui` size, still at the body's line height.
    @Test func smallProseIsOneStepUnderTheThread() {
        let ramp = SHTypeRamp(scale: 1)
        #expect(SHProseSize.regular.step == 0 && SHProseSize.small.step == 1)
        #if os(macOS)
        #expect(ramp.font(.body) == Font.system(size: 14, weight: .regular, design: .default))
        #expect(ramp.font(.body, size: .small) == Font.system(size: 13, weight: .regular, design: .default))
        #expect(ramp.font(.headline, size: .small) == Font.system(size: 12, weight: .semibold, design: .default))
        #endif
        #expect(ramp.lineSpacing(.body, size: .small) > 0 && ramp.lineSpacing(.body, size: .small) <= ramp.lineSpacing(.body))
    }

    @Test(arguments: [1.0, 1.25])
    func leadingScalesWithTextSize(scale: Double) {
        let saved = ThemeStore.shared.textScale
        defer { ThemeStore.shared.textScale = saved }
        ThemeStore.shared.textScale = 1
        let base = SHTextStyle.body.lineSpacing
        ThemeStore.shared.textScale = CGFloat(scale)
        #expect(ThemeStore.shared.typeRamp.scale == CGFloat(scale))
        #expect(SHTextStyle.body.lineSpacing >= base)
        #expect(SHTextStyle.body.lineSpacing > SHTextStyle.ui.lineSpacing, "prose is looser than controls")
    }

    @Test(arguments: [(1.0, 22.0, 28.0, 36.0), (0.85, 19.0, 24.0, 31.0), (1.2, 26.0, 34.0, 43.0)])
    func rowHeightsScaleWithDensityAndRoundToWholePoints(density: Double, compact: Double, row: Double, comfortable: Double) {
        let saved = ThemeStore.shared.density
        defer { ThemeStore.shared.density = saved }
        ThemeStore.shared.density = CGFloat(density)
        #expect(SH.Height.rowCompact == CGFloat(compact))
        #expect(SH.Height.row == CGFloat(row))
        #expect(SH.Height.rowComfortable == CGFloat(comfortable))
        #expect(SH.Height.controlS == 24 && SH.Height.controlM == 28 && SH.Height.controlL == 32 && SH.Height.touch == 44)
    }

    @Test func everyAgentStateHasAWordAndOnlyAttentionGlows() {
        for state in AgentState.allCases { #expect(!state.label.isEmpty, "\(state)") }
        #expect(Set(AgentState.allCases.map(\.label)).count == AgentState.allCases.count, "each state reads differently")
        #expect(AgentState.allCases.filter(\.glows) == [.attention])
        #expect(AgentState.allCases.filter(\.isHollow) == [.queued])
    }

    @Test func agentStatesUseTheirStateColors() {
        let sh = Color.sh
        #expect(AgentState.running.color == sh.running && AgentState.attention.color == sh.lantern)
        #expect(AgentState.done.color == sh.done && AgentState.failed.color == sh.failed && AgentState.stuck.color == sh.failed)
        #expect(AgentState.attention.textColor == sh.lanternText && AgentState.attention.tint == sh.lanternTint)
        #expect(AgentState.idle.tint == nil && AgentState.queued.tint == nil)
    }
}
