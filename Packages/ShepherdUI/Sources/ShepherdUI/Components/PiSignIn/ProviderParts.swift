import SwiftUI

/// The measures the sign-in surfaces draw (PiAuthStates, SettingsPiSignIn, the SignIn* and
/// PiImport* boards).
public enum SHPiSignInMetrics {
    public static let menuButton: CGFloat = 26
    public static let menuGlyph: CGFloat = 13
    /// The sheets.
    public static let sheetWidth: CGFloat = 500
    public static let sheetTitleSize: CGFloat = 15
    public static let sheetTitleLine: CGFloat = 20
    public static let sheetSubtitleSize: CGFloat = 13
    public static let sheetSubtitleLine: CGFloat = 19.0 / 13
    public static let sheetTop: CGFloat = 20
    public static let sheetInset: CGFloat = 22
    /// The foot: 56pt at least, its words 18 apart.
    public static let footerHeight: CGFloat = 56
    public static let footerGap: CGFloat = 18
    /// A sign-in step: 10pt over and under, 16 before its state's word (12.5).
    public static let stepVertical: CGFloat = 10
    public static let stepGap: CGFloat = SH.Space.xl
    public static let stepWordSize: CGFloat = 12.5
    /// The device code's box and a failure's: radius 12 and 10, the failure's left bar 2pt.
    public static let deviceCodeRadius: CGFloat = 12
    public static let deviceCodeTop: CGFloat = 18
    public static let deviceCodeBottom: CGFloat = 14
    public static let failureRadius: CGFloat = 10
    public static let failureBar: CGFloat = 2
    /// A sheet's body: 18 under the header, 20 over the footer, its blocks 14 apart.
    public static let bodyTop: CGFloat = 18
    public static let bodyBottom: CGFloat = 20
    public static let bodyGap: CGFloat = 14
    /// A sheet's prose (13) and note (12.5), and their leading.
    public static let proseSize: CGFloat = 13
    public static let noteProseSize: CGFloat = 12.5
    public static let proseLeading: CGFloat = 1.5
    /// Mono inside sheet prose ("~/.pi/agent", "github.com/login/device").
    public static let proseMonoSize: CGFloat = 12.5
    /// A step's words.
    public static let stepTitleSize: CGFloat = 13
    public static let stepDetailSize: CGFloat = 12
    public static let deviceCodeSize: CGFloat = 26
    public static let deviceCodeTracking: CGFloat = 0.12
    public static let timeSize: CGFloat = 11
    /// The not-signed-in card: radius 14, 14 over and under and 16 in, 13pt words on 18pt lines, the line 3pt under its title and the
    /// actions 10pt under the line.
    public static let noticeRadius: CGFloat = 14
    public static let noticeVertical: CGFloat = 14
    public static let noticeHorizontal: CGFloat = 16
    public static let noticeTitleSize: CGFloat = 13
    public static let noticeMonoSize: CGFloat = 12.5
    public static let noticeLine: CGFloat = 18.0 / 13
    public static let noticeGap: CGFloat = 3
    public static let noticeActionsTop: CGFloat = 10
}

/// What a provider's sign-in reads: a dot, a word, then details.
public struct SHProviderStatus: Equatable, Sendable {
    public enum Dot: Sendable {
        /// `done`, filled: signed in, a key, a variable.
        case on
        /// `lantern`, filled: expired.
        case attention
        /// A hollow `textTertiary` ring: not signed in, no key needed.
        case off
        /// A `running` ring with a dot: signing in.
        case live
    }

    public enum Tone: Sendable { case primary, secondary, tertiary, attention }

    public struct Part: Equatable, Sendable {
        public var text: String
        public var mono: Bool
        public var small: Bool
        public var tone: Tone
        /// Starts a new "·" group; false joins the part before (a key and its source label).
        public var separated: Bool
        /// Truncate in the middle: a command.
        public var middle: Bool

        public init(_ text: String, mono: Bool = false, small: Bool = false, tone: Tone = .secondary, separated: Bool = true,
                    middle: Bool = false) {
            self.text = text
            self.mono = mono
            self.small = small
            self.tone = tone
            self.separated = separated
            self.middle = middle
        }
    }

    public var dot: Dot
    public var word: String
    public var wordTone: Tone
    public var parts: [Part]
    /// The word shimmers (signing in).
    public var live: Bool

    public init(dot: Dot, word: String, wordTone: Tone = .primary, parts: [Part] = [], live: Bool = false) {
        self.dot = dot
        self.word = word
        self.wordTone = wordTone
        self.parts = parts
        self.live = live
    }
}

/// Where a key comes from, after its mask.
public enum SHKeySource: Equatable, Sendable {
    /// The key the import copied from the user's pi.
    case copiedFromYourPi
    /// A `$NAME` reference, read from the login shell when an agent starts.
    case variable(String)
    /// A `!command`, run when the key is first needed.
    case command(String)

    /// The status line's parts for it, joined to the key before them.
    public var parts: [SHProviderStatus.Part] {
        switch self {
        case .copiedFromYourPi: [.init("copied from pi", tone: .tertiary, separated: false)]
        case .variable(let name): [.init("reads", tone: .tertiary, separated: false),
                                   .init("$" + name, mono: true, small: true, separated: false)]
        case .command: [.init("command not supported", tone: .tertiary, separated: false)]
        }
    }
}

/// The ⋯ button that opens a provider's menu: a 26pt circle, "More for Anthropic".
public struct SHProviderMenuButton<Items: View>: View {
    let name: String
    let items: Items
    @State private var hovering = false

    public init(for name: String, @ViewBuilder items: () -> Items) {
        self.name = name
        self.items = items()
    }

    public var body: some View {
        let sh = Color.sh
        let M = SHPiSignInMetrics.self
        Menu {
            items
        } label: {
            Image(systemName: "ellipsis")
                .font(.shSans(M.menuGlyph, .medium))
                .foregroundStyle(sh.textSecondary)
                .frame(width: M.menuButton, height: M.menuButton)
                .background(hovering ? sh.bgHover : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .shAnimation(.hover, value: hovering)
        .accessibilityLabel("More for \(name)")
    }
}
