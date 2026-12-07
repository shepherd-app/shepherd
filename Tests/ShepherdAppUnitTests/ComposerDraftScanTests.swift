import Foundation
import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// What the composers read from the draft on each key costs the word being typed, not the draft:
/// a long draft (a pasted log, a spec) must not stall the keys typed into it.
@Suite("Composer draft scans")
struct ComposerDraftScanTests {
    /// About 4.6 MB, with a non-ASCII word so the draft is not an ASCII fast path.
    private static let prose = String(repeating: "The quick brown fox jumps over the lazy dög. ", count: 100_000) + "and on"
    /// The same plain words at a tenth of the length: a scan that reads only the word being typed
    /// costs the same on both, one that reads the draft costs ten times more on the long one.
    private static let shortProse = String(repeating: "The quick brown fox jumps over the lazy dög. ", count: 10_000) + "and on"

    /// The best of seven runs of fifty scans, so one scheduler pause on a busy machine does not skew a ratio.
    private static func best(of runs: Int = 7, _ body: () -> Void) -> Duration {
        (0..<runs).map { _ in ContinuousClock().measure { for _ in 0..<50 { body() } } }.min() ?? .zero
    }

    /// The long draft's scan is no more than a few times the short one's (plus a floor for timer noise).
    private static func scalesWithTheWordNotTheDraft(_ scan: String, short: Duration, long: Duration, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(long < short * 4 + .microseconds(200), "\(scan): \(long) on the long draft vs \(short) on one a tenth of its length", sourceLocation: sourceLocation)
    }

    @Test(.timingSensitive) func scanningABigDraftCostsTheWordBeingTyped() {
        var token: ComposerCommandToken?
        var mention: ComposerMention?
        var otherVerb: (verb: SlashLogin.Verb, partial: String)?
        var proseAfterLogin: (verb: SlashLogin.Verb, partial: String)?
        var times: [(String, Duration, Duration)] = []
        for (prose, isLong) in [(Self.shortProse, false), (Self.prose, true)] {
            let otherCommand = "/review " + prose
            let loginThenProse = "/login " + prose
            let measured = [
                ("the / and $ token", Self.best { token = ComposerCommandToken.token(in: prose) }),
                ("the @ mention", Self.best { mention = ComposerMention.token(in: prose) }),
                ("a first word that is no /login verb", Self.best { otherVerb = SlashLogin.argumentQuery(otherCommand) }),
                ("prose after /login", Self.best { proseAfterLogin = SlashLogin.argumentQuery(loginThenProse) }),
            ]
            #expect(token == nil && mention == nil && otherVerb == nil && proseAfterLogin == nil, "the draft is plain words")
            if isLong { times = zip(times, measured).map { ($0.0, $0.1, $1.1) } } else { times = measured.map { ($0.0, $0.1, .zero) } }
        }
        for (scan, short, long) in times { Self.scalesWithTheWordNotTheDraft(scan, short: short, long: long) }
    }

    /// Both fields publish the draft as an NSString hands it over, which Swift reads through the
    /// NSString: copying the words before the sigil costs the whole draft there.
    @Test(.timingSensitive) func scanningABridgedDraftCostsTheWordBeingTyped() {
        var token: ComposerCommandToken?
        var mention: ComposerMention?
        var times: [(String, Duration, Duration)] = []
        for (prose, isLong) in [(Self.shortProse, false), (Self.prose, true)] {
            let command = NSString(string: prose + " /rev") as String
            let mentioned = NSString(string: prose + " @Check") as String
            let measured = [
                ("the / and $ token", Self.best { token = ComposerCommandToken.token(in: command) }),
                ("the @ mention", Self.best { mention = ComposerMention.token(in: mentioned) }),
            ]
            #expect(token?.text == "rev" && mention?.text == "Check", "the last word is the one being typed")
            if isLong { times = zip(times, measured).map { ($0.0, $0.1, $1.1) } } else { times = measured.map { ($0.0, $0.1, .zero) } }
        }
        for (scan, short, long) in times { Self.scalesWithTheWordNotTheDraft("bridged " + scan, short: short, long: long) }
    }

    /// SwiftUI compares a picker's state on every write, and that state holds the mention: two
    /// keys' mentions (or tokens) of a bridged draft compare by the typed word, not the prefix.
    @Test(.timingSensitive) func comparingTwoKeysCostsTheWordBeingTyped() {
        var times: [(String, Duration, Duration)] = []
        for (prose, isLong) in [(Self.shortProse, false), (Self.prose, true)] {
            let before = ComposerMention.token(in: NSString(string: prose + " @Che") as String)
            let after = ComposerMention.token(in: NSString(string: prose + " @Chec") as String)
            let tokenBefore = ComposerCommandToken.token(in: NSString(string: prose + " /re") as String)
            let tokenAfter = ComposerCommandToken.token(in: NSString(string: prose + " /rev") as String)
            #expect(before != nil && after != nil && tokenBefore != nil && tokenAfter != nil)

            var mentionsEqual = true
            var tokensEqual = true
            let measured = [
                ("two keys' mentions", Self.best { mentionsEqual = before == after }),
                ("two keys' tokens", Self.best { tokensEqual = tokenBefore == tokenAfter }),
            ]
            #expect(!mentionsEqual && !tokensEqual, "each key typed a different word")
            if isLong { times = zip(times, measured).map { ($0.0, $0.1, $1.1) } } else { times = measured.map { ($0.0, $0.1, .zero) } }
        }
        for (compare, short, long) in times { Self.scalesWithTheWordNotTheDraft("comparing " + compare, short: short, long: long) }
    }
}
