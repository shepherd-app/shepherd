import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// AskPics on a real server: an image path is drawn only from the places it allows (the thread's folders, Shepherd's
/// captures, a design's exports, the temporary folders), after symlinks are resolved; anything else gets no picture.
@Suite("Question pictures on the server", .integrationTimeLimit)
struct QuestionPictureServerTests {
    /// A picture outside every allowed place: one of the repository's own boards (read only).
    static let repositoryBoard = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("docs/design/boards/AskPics.png")

    @Test func imagePathsAreDrawnOnlyFromTheAllowedPlaces() async throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let server = scratch.server
        let roots = server.questionPictureRoots(["/acme-web"])
        #expect(roots.contains("/acme-web") && roots.contains("/tmp") && roots.contains(NSTemporaryDirectory()))
        #expect(roots.contains(ShepherdPaths.capturesDirectory().path))

        let folder = try makeScratchDirectory("qp-thread")
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = try Data(contentsOf: Self.repositoryBoard)
        try board.write(to: folder.appendingPathComponent("shot.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.png"), withDestinationURL: Self.repositoryBoard)
        let specs: [QuestionPictureSpec?] = [
            QuestionPictureSpec(path: folder.appendingPathComponent("shot.png").path),
            QuestionPictureSpec(path: Self.repositoryBoard.path),
            QuestionPictureSpec(path: folder.appendingPathComponent("link.png").path),
            nil,
        ]
        let drawn = await withCheckedContinuation { continuation in
            server.drawQuestionPictures(specs, folders: [folder.path]) { continuation.resume(returning: $0) }
        }
        #expect(Set(drawn.keys) == [1], "only the file in the thread's folder; never the board elsewhere, nor a link to it")
    }
}
