import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The glyphs a board names, each drawn one way: the SF Symbol and the fill variant the board
/// shows (`bolt` is not `bolt.fill`). A glyph that appears in more than one place (a chip, a row,
/// a menu, the iPhone and the Mac) is a case here, and a view draws it through `SHGlyph` (or the
/// component that wraps it, such as `SHFastBolt`) instead of naming the symbol again, so the
/// places cannot drift. `DesignRulesTests` fails when a registered symbol name appears as a raw
/// string anywhere else.
///
/// Add a case when a design introduces a glyph that more than one view draws, with the board it
/// comes from. A glyph the board draws that no SF Symbol matches is drawn as a shape beside this
/// enum, and its case says so.
public enum SHGlyph: CaseIterable, Sendable {
    /// A raised service tier (Fast): the filled bolt. The composer boards' bolt.
    case fastBolt
    /// An automation: the outline bolt. The sidebar, Automations and the iOS home's bolt.
    case automation
    /// A repository: repo chips and headers.
    case repository
    /// A remote host: Settings and the command palette's outward radio waves.
    case remoteConnection
    /// A popup's up-down pair (ProjectLead-Settings*, the Settings boards' dropdowns): the outline chevrons, never `chevron.down`.
    case popupChevrons
    /// A file: the Project task card's file chip and the Files tab's rows (ProjectLead-Question, -Started), outline `doc.text`.
    case document
    /// A settled step, task or thread (ProjectLead-Resolved): the outline `checkmark.circle`, never the filled one.
    case resolved
    /// A step the worker marked failed. The boards draw none; it is the resolved glyph's outline circle with a cross.
    case failedStep
    /// Git (GitDesignPublish, GitDesignChanges, DesignGitStatus): the toolbar chip, the share sheet and the panel header. Also the subagent and branch glyphs.
    case gitBranch
    /// A pinned space (the user's request, 2026-10-16; no board): the outline pin beside its name.
    case pin
    /// Response visibility: the finished reply’s measured timing.
    case responseTiming
    /// Hooks (HooksSettings, HookThreadScene): the composer's hook glyph and Settings › Hooks in
    /// the nav. The boards draw no symbol of their own; a path with a point where it is caught.
    case hook
    /// A skill (SentCommandsA's "Used skill" line; the composer's skill chip): the outline book.
    case skill
    /// Mute a thread's notifications (the brief for the notification follow-ups; no board): the Mac's thread
    /// options menu, the iPhone's row menu and its Notifications settings.
    case mute
    /// The two supervision queues: jump to a thread, or review changes.
    case nextThread, reviewQueue
    /// A screen capture in a thread (CaptureThread, MobileCapture): the filled triangle before "Capture".
    case capture
    /// Dictation (DictationA, DictationAPhone): the composer's mic, at rest and while listening.
    case dictation
    /// A loop (LoopsList, LoopCycle): Loops in the nav, a loop's metric trigger, and the iPhone's tab.
    case loops
    /// Usage (UsageA2): the Usage page in the nav, the command palette and the iPhone's entry. The boards draw no symbol of its own.
    case usage
    /// Sync: re-sync a design or design system from its source, and a sign-in shared with your terminal pi. The same circling arrows as `loops`.
    case resync
    /// A loop's journal (LoopPhone's ••• menu, Journal): the outline book, the same as `skill`.
    case journal
    /// A thread group (GroupsB): its row in Groups and Pinned, and Add to Group's groups. Not `square.stack`, which is a Project's.
    case threadGroup
    /// A design's pages: the page rows in the mention picker, and the iPad design header's page menu.
    case designPage

    /// The SF Symbol that draws it, fill variant included.
    public var symbolName: String {
        switch self {
        case .fastBolt: "bolt.fill"
        case .automation: "bolt"
        case .repository: "book.closed"
        case .remoteConnection: "dot.radiowaves.left.and.right"
        case .popupChevrons: "chevron.up.chevron.down"
        case .document: "doc.text"
        case .resolved: "checkmark.circle"
        case .failedStep: "xmark.circle"
        case .gitBranch: "arrow.triangle.branch"
        case .pin: "pin"
        case .responseTiming: "stopwatch"
        case .hook: "point.topright.arrow.triangle.backward.to.point.bottomleft.scurvepath"
        case .skill, .journal: "book"
        case .mute: "bell.slash"
        case .nextThread: "arrow.down.circle"
        case .reviewQueue: "list.bullet.rectangle"
        case .capture: "arrowtriangle.right.fill"
        case .dictation: "mic"
        case .loops, .resync: "arrow.triangle.2.circlepath"
        case .threadGroup, .designPage: "rectangle.stack"
        case .usage: "chart.bar"
        }
    }

    public var image: Image { Image(systemName: symbolName) }

    /// The design's comment actions, shared by its cards and canvas threads.
    public enum Design: String, Sendable {
        case resolveComment = "checkmark"

        public var image: Image { Image(systemName: rawValue) }
    }

    /// Static outline artwork supplied with the Settings boards. Keep this native so controls
    /// retain their accessibility actions rather than mounting the board's HTML.
    public enum Settings: String, CaseIterable {
        case search, worktrees, computer, browserSearch

        public var resourceURL: URL? {
            Bundle.module.url(forResource: rawValue, withExtension: "svg", subdirectory: "Glyphs")
        }

        @MainActor public var image: Image {
            #if os(macOS)
            Image(nsImage: Self.artwork[self]!).renderingMode(.template)
            #else
            Image(systemName: fallbackSymbol)
            #endif
        }

        #if os(macOS)
        @MainActor private static let artwork: [Settings: NSImage] = Dictionary(uniqueKeysWithValues: allCases.map { glyph in
            guard let url = glyph.resourceURL,
                  let image = NSImage(contentsOf: url) else {
                preconditionFailure("Missing Settings glyph: \(glyph.rawValue)")
            }
            image.isTemplate = true
            return (glyph, image)
        })
        #else
        private var fallbackSymbol: String {
            switch self {
            case .search, .browserSearch: "magnifyingglass"
            case .worktrees: "arrow.branch"
            case .computer: "desktopcomputer"
            }
        }
        #endif
    }
}
