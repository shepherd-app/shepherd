import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// The question dock's pictures (`NativeQuestionPictures`) fetched through the thread's images: a fetch the thread's images stop
/// under the dock is asked for again, so the picture doesn't stay on "Drawing…"; one the dock itself stops is not.
@MainActor
@Suite("Question pictures", .timeLimit(.minutes(1)))
struct NativeQuestionPicturesTests {
    typealias Images = NativeThreadImagesTests

    static let id = "q:q|0|x"
    static let png = Images.image(side: 100)

    static func prompt() -> NativeQuestionPrompt {
        NativeQuestionPrompt(dialog: NativeThreadDialog(id: "q", kind: .input, title: "Which?", options: ["A", "B"], placeholder: "Say anything",
                                                        pictures: [NativeQuestionPicture(option: 1, imageID: id, width: 100, height: 100,
                                                                                         byteCount: png.count)]))
    }

    @Test func fullscreenIsCapabilityGatedAndReadsOnlyTheRequestedOption() async {
        let query = NativeQuestionPreview(sessionID: "s", generation: "g", dialogID: "q", option: 2, token: UUID())
        let command = NativeThreadRequest.questionPreview(query)
        #expect(RemoteHostClient.missingCapability(command, capabilities: []) != nil)
        #expect(RemoteHostClient.missingCapability(command, capabilities: [RemoteProtocol.nativeQuestionPreviewCapability]) == nil)
        #expect(RemoteHostClient.isRead(command))
        let host = Images.Host([query.token.uuidString: Images.png])
        let fetch: NativeThreadImages.Fetch = { request in
            guard case .questionPreview(let piece) = request, piece.option == 2 else { return .failure(code: "unexpected", message: "") }
            return try await host.answer(.image(expectedSessionID: piece.sessionID, imageID: piece.token.uuidString, offset: piece.offset))
        }
        let image = await NativeQuestionPictures.preview(query, fetch: fetch) { true }
        #expect(image?.width == 100)
        #expect(host.asked.map(\.offset) == [0, NativeImage.chunkBytes, 2 * NativeImage.chunkBytes])
        host.lie = { piece in
            var copy = piece
            copy.totalBytes = Int.max
            return copy
        }
        #expect(await NativeQuestionPictures.preview(query, fetch: fetch) { true } == nil)
        #expect(host.asked.count == 4)
    }

    @Test func cancellationAndStaleReadsDropLateBytes() async throws {
        let query = NativeQuestionPreview(sessionID: "s", generation: "g", dialogID: "q", option: 1, token: UUID())
        for cancel in [false, true] {
            let gate = Images.Gate()
            defer { gate.releaseAll() }
            let host = Images.Host([query.token.uuidString: Images.png])
            host.gate = gate
            var current = true
            let task = Task {
                await NativeQuestionPictures.preview(query, fetch: { _ in
                    try await host.answer(.image(expectedSessionID: "s", imageID: query.token.uuidString, offset: 0))
                }, current: { current })
            }
            try await Images.registered("preview held") { host.active == 1 }
            if cancel { task.cancel() } else { current = false }
            gate.releaseAll()
            #expect(await task.value == nil)
            #expect(host.asked.count == 1)
        }
    }

    static func isDrawn(_ picture: NativeQuestionPictures.Picture?) -> Bool {
        if case .drawn? = picture { return true }
        return false
    }

    @Test func aPendingOrFailedFetchNeverFallsBackToAnUnrelatedWholePicture() async throws {
        let host = Images.Host([:]), gate = Images.Gate()
        host.gate = gate
        let images = Images.store(host)
        let pictures = NativeQuestionPictures()
        let prompt = Self.prompt()
        pictures.hold("whole-board", try #require(NativeQuestionPictures.decode(Self.png)))
        defer { pictures.cancel(); gate.releaseAll(); images.cancelAll() }
        pictures.load(prompt, from: images)
        try await Images.registered("the host is fetching the crop") { host.active == 1 }
        #expect(pictures.picture(prompt.options[0]) == .loading)
        gate.releaseAll()
        try await Images.registered("the cropped picture was unavailable") { pictures.missing.contains(Self.id) }
        #expect(pictures.picture(prompt.options[0]) == nil)
        #expect(host.asked.map(\.id) == [Self.id])
    }

    @Test func aFetchTheThreadsImagesStopIsAskedForAgain() async throws {
        let host = Images.Host([Self.id: Self.png]), gate = Images.Gate()
        host.gate = gate
        let images = Images.store(host)
        let pictures = NativeQuestionPictures()
        let prompt = Self.prompt()
        defer { pictures.cancel(); gate.releaseAll(); images.cancelAll() }
        pictures.load(prompt, from: images)
        try await Images.registered("the first fetch is held") { host.active == 1 }
        // What a new session, or the thread letting go of its pieces, does while the question is open.
        images.cancelAll()
        try await Images.registered("the dock asked again") { images.started == 2 }
        gate.releaseAll()
        try await Images.registered("the picture is drawn") { Self.isDrawn(pictures.picture(prompt.options[0])) }
    }

    @Test func aFetchTheDockStopsIsNotAskedForAgain() async throws {
        let host = Images.Host([Self.id: Self.png]), gate = Images.Gate()
        host.gate = gate
        let images = Images.store(host)
        let pictures = NativeQuestionPictures()
        let prompt = Self.prompt()
        defer { gate.releaseAll(); images.cancelAll() }
        pictures.load(prompt, from: images)
        try await Images.registered("the first fetch is held") { host.active == 1 }
        // The dock left the screen.
        pictures.cancel()
        try await Images.registered("the fetch let go") { images.inFlight == 0 }
        for _ in 0..<100 { await Task.yield() }
        #expect(images.started == 1, "nothing asked again for a dock that is gone")
        #expect(!Self.isDrawn(pictures.picture(prompt.options[0])))
    }
}
