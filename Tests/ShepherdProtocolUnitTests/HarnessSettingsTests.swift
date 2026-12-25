import Foundation
import Testing
import ShepherdProtocol

@Suite("Harness settings")
struct HarnessSettingsTests {
    typealias Option = HarnessSettings.Option

    @Test func everySettingHasOneIDAndAcceptsItsDefault() {
        #expect(Set(HarnessSettings.all.map(\.id)).count == HarnessSettings.all.count)
        #expect(HarnessSettings.all.allSatisfy { $0.accepts($0.defaultValue) })
        #expect(HarnessSettings.all.allSatisfy { !($0.subtitle ?? "").contains("Shared with") }, "each harness keeps its own")
    }

    /// Untouched settings are today's behavior.
    @Test(arguments: [
        ("pi", Option.answerStyle, "default"), ("pi", Option.commandTimeLimit, "1200"), ("pi", Option.retries, "3"),
        ("pi", Option.responseTimeout, "300000"), ("pi", Option.cacheWarming, "streaming"),
        ("kestrel", Option.compactAt, "default"), ("kestrel", Option.trimToolOutput, "on"),
        ("claude", Option.memory, "off"), ("claude", Option.webAccess, "on"), ("claude", Option.commitCredit, "on"),
        ("codex", Option.askFirst, "off"), ("codex", Option.webAccess, "default"),
        ("muse", Option.askFirst, "off"), ("muse", Option.shareForTraining, "off"), ("antigravity", Option.askFirst, "off"),
    ])
    func aMissingValueIsTheDefault(harness: String, option: String, value: String) {
        #expect(HarnessSettings.value(harness, option, in: [:]) == value)
    }

    @Test func thePagesCardsAndFootnotesFollowTheBoards() {
        #expect(HarnessSettings.sections(of: "claude").map(\.title) == ["Behavior", "Context", "Privacy"])
        #expect(HarnessSettings.sections(of: "codex").map(\.title) == ["Behavior", "Context", "Permissions", "Privacy"])
        #expect(HarnessSettings.sections(of: "pi").map(\.footnote) == ["Applies from the next message.", "Applies to new threads and restarted threads."])
        #expect(HarnessSettings.sections(of: "muse").last?.footnote == "Applies after the thread restarts. Sharing changes affect later content only.")
        #expect(HarnessSettings.sections(of: "kestrel").map(\.footnote) == ["Applies to new threads."])
        #expect(HarnessSettings.sections(of: "claude").first?.footnote == "Applies from the next message. Memory applies to new threads.")
    }

    /// Claude Code stops under 90% of a 200K window by itself, and 90% is Codex's own limit.
    @Test(arguments: ["claude", "codex"])
    func ninetyPercentIsNotOfferedWhereItWouldChangeNothing(harness: String) throws {
        let setting = try #require(HarnessSettings.setting(harness, Option.compactAt))
        #expect(setting.accepts("80") && !setting.accepts("90"))
        #expect(HarnessSettings.setting("kestrel", Option.compactAt)?.accepts("90") == true)
    }

    @Test func choosingTheDefaultForgetsTheValueAndKeepsWhatIsUnknown() {
        let newer: HarnessSettings.Values = ["claude": ["someday": "x"], "osprey": ["answerStyle": "loud"]]
        let off = HarnessSettings.changing(newer, harness: "claude", option: Option.webAccess, to: "off")
        #expect(off == ["claude": ["someday": "x", "webAccess": "off"], "osprey": ["answerStyle": "loud"]])
        #expect(HarnessSettings.changing(off, harness: "claude", option: Option.webAccess, to: "on") == newer)
        #expect(HarnessSettings.changing(off, harness: "claude", option: Option.webAccess, to: nil) == newer)
        #expect(HarnessSettings.changing([:], harness: "claude", option: Option.memory, to: "off") == [:])
    }

    /// An earlier build's Claude Code limit is still stored and sent: it draws no row and runs as nothing.
    @Test func claudeCodeHasNoCommandTimeLimit() {
        let stored: HarnessSettings.Values = ["claude": [Option.commandTimeLimit: "600", Option.memory: "on"]]
        #expect(HarnessSettings.setting("claude", Option.commandTimeLimit) == nil)
        #expect(HarnessSettings.isRetired("claude", Option.commandTimeLimit))
        #expect(!HarnessSettings.isRetired("pi", Option.commandTimeLimit))
        #expect(HarnessSettings.value("claude", Option.commandTimeLimit, in: stored) == "")
        #expect(HarnessSettings.value("claude", Option.memory, in: stored) == "on")
    }

    /// A newer app's choice shows as it is and runs as the default.
    @Test func aValueThisVersionDoesNotOfferShowsRawAndRunsAsTheDefault() throws {
        let setting = try #require(HarnessSettings.setting("codex", Option.webAccess))
        let values: HarnessSettings.Values = ["codex": ["webAccess": "cached"]]
        #expect(setting.shown(in: values) == "cached" && setting.title(of: "cached") == "cached")
        #expect(setting.value(in: values) == "default")
    }

    @Test func theChangeAndTheSettingsRoundTripAndAnOlderHostSendsNone() throws {
        let change = HostSettingChange.harnessOption(harness: "muse", option: Option.askFirst, value: "on")
        #expect(try JSONDecoder().decode(HostSettingChange.self, from: JSONEncoder().encode(change)) == change)
        #expect(change.capability == RemoteProtocol.hostSettingsHarnessOptionsCapability)
        var settings = HostSettings()
        settings.apply(change)
        #expect(settings.harnessOptions == ["muse": ["askFirst": "on"]])
        #expect(try JSONDecoder().decode(HostSettings.self, from: JSONEncoder().encode(settings)).harnessOptions == settings.harnessOptions)
        var older = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        older["harnessOptions"] = nil
        let decoded = try JSONDecoder().decode(HostSettings.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(decoded.harnessOptions.isEmpty)
    }

    /// The fleet keeps Kestrel's two apart from Pi's.
    @Test func kestrelSyncsItsOwnCompactAtAndTrim() throws {
        var settings = HostSettings(compactAtPercent: 60)
        #expect(FleetHostSetting.kestrelCompactAtPercent.isDefault(in: settings))
        settings.apply(.harnessOption(harness: "kestrel", option: Option.compactAt, value: "80"))
        #expect(FleetHostSetting.kestrelCompactAtPercent.json(in: settings) == "80")
        #expect(FleetHostSetting.compactAtPercent.json(in: settings) == "60")
        #expect(FleetHostSetting.kestrelCompactAtPercent.change(fromJSON: "80")
            == .harnessOption(harness: "kestrel", option: Option.compactAt, value: "80"))
        #expect(FleetHostSetting.kestrelCompactAtPercent.change(fromJSON: "null")
            == .harnessOption(harness: "kestrel", option: Option.compactAt, value: nil))
        #expect(FleetHostSetting.kestrelTrimToolOutput.change(fromJSON: "false")
            == .harnessOption(harness: "kestrel", option: Option.trimToolOutput, value: "off"))
        #expect(FleetHostSetting.kestrelTrimToolOutput.change(fromJSON: "7") == nil)
    }
}
