import ShepherdTestSupport
import Testing

/// Every ChangesPreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension ChangesPreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case changesSplit
        case changesScope
        case changesBase
        case changesWithDamagedBaseRecents
        case changesBaseFailed
        case changesUnified
        case changesLastTurn
        case changesWide
        case changesNarrow
        case changesWrapped
        case changesScrolled
        case changesStates
        case changesWithUnreadableTurnHistory
        case changesComponents
        case changesLargeLineNumbers
        case changesOnTheBase

        /// The surfaces that wait until Vision no longer reads their loading text (`Preview.render(untilGone:)`).
        static let readingText: [Surface] = [.changesBaseFailed]
    }

    @Test(arguments: Surface.allCases.filter { !Surface.readingText.contains($0) })
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .changesSplit: try await changesSplit()
        case .changesScope: try await changesScope()
        case .changesBase: try await changesBase()
        case .changesWithDamagedBaseRecents: try await changesWithDamagedBaseRecents()
        case .changesBaseFailed: try await changesBaseFailed()
        case .changesUnified: try await changesUnified()
        case .changesLastTurn: try await changesLastTurn()
        case .changesWide: try await changesWide()
        case .changesNarrow: try await changesNarrow()
        case .changesWrapped: try await changesWrapped()
        case .changesScrolled: try await changesScrolled()
        case .changesStates: try await changesStates()
        case .changesWithUnreadableTurnHistory: try await changesWithUnreadableTurnHistory()
        case .changesComponents: try await changesComponents()
        case .changesLargeLineNumbers: try await changesLargeLineNumbers()
        case .changesOnTheBase: try await changesOnTheBase()
        }
    }

    @Test(.needsTextRecognition, arguments: Surface.readingText)
    func everySurfaceReadingTextRenders(_ surface: Surface) async throws {
        try await everySurfaceRenders(surface)
    }
}
