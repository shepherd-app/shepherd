import ShepherdTestSupport
import Testing

/// Every SkillsBrowsePreviewTests surface with no check of its own beyond rendering: each is built, waits for its `ready` condition, and is drawn in light
/// and dark, which fails if the draw is blank. One test per family; `SHEPHERD_PREVIEW_ONLY=<name>` renders just the surfaces whose name has it.
extension SkillsBrowsePreviewTests {
    enum Surface: String, CaseIterable, Sendable {
        case nameTaken
        case offline
    }

    /// Both wait until Vision no longer reads "Loading skills.sh".
    @Test(.needsTextRecognition, arguments: Surface.allCases)
    func everySurfaceRenders(_ surface: Surface) async throws {
        guard Preview.selects(surface.rawValue) else { return }
        switch surface {
        case .nameTaken: try await nameTaken()
        case .offline: try await offline()
        }
    }
}
