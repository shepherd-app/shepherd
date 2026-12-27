import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// AskPics on a real server: an image path is drawn only from the places it allows (the thread's folders, Shepherd's
/// captures, a design's exports, the temporary folders), after symlinks are resolved; anything else gets no picture.
@Suite("Question pictures on the server", .serialized, .integrationTimeLimit)
struct QuestionPictureServerTests {
    /// A picture outside every allowed place: one of the repository's own boards (read only).
    static let repositoryBoard = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("docs/design/boards/AskPics.png")

    @Test(arguments: [false, true])
    func resizeDuringBoardCropDiscardsTheBitmap(_ upgrade: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let server = h.server, design = try await h.emptyDesign()
        let path = DesignToolsStoreTests.a
        _ = try await DesignToolsStoreTests().draw(h, design, [path: DesignToolsStoreTests.chips()])
        let image = BrowserImage(data: ThreadEventTests.solidPNG(width: 390, height: 844).base64EncodedString(), mimeType: "image/png")
        let spec = QuestionPictureSpec(design: design.id.rawValue, board: path.rawValue, crop: [0, 0, 100, 100])
        func draw() async -> QuestionPictureDrawn? {
            await withCheckedContinuation { continuation in
                server.drawQuestionPictures([spec], folders: []) { continuation.resume(returning: $0[1]) }
            }
        }
        server.onDesignRender = { _, respond in respond(.success(.init(image: image, text: ""))) }
        let initial = try #require(await draw())
        #expect(initial.width == 100 && initial.height == 100)
        let source = try #require(initial.source)
        #expect(source.cssWidth == 390 && source.cssHeight == 844)
        let widths = Locked<[Double]>([])
        server.onDesignRender = { job, respond in
            let answer = Locked(respond)
            let attempt = widths.withValue { values -> Int in
                values.append(job.files.index.boards[path]?.w ?? 0)
                return values.count
            }
            guard attempt == 1 else { respond(.success(.init(image: image, text: ""))); return }
            Task {
                do {
                    // Same bitmap bytes and aspect ratio, different canvas coordinates.
                    _ = try await server.updateDesignIndex(design.id, patch: .object(["boards": .object([path.rawValue: .object([
                        "x": .number(0), "y": .number(0), "w": .number(780), "h": .number(1688),
                    ])])]))
                    answer.withValue { $0(.success(.init(image: image, text: ""))) }
                } catch {
                    Issue.record("Scratch resize failed")
                    answer.withValue { $0(.failure(.init(code: "test_failed", message: "Resize failed"))) }
                }
            }
        }
        func preview() async -> QuestionPictureDrawn? {
            await withCheckedContinuation { continuation in
                server.drawQuestionPreview(source, folders: []) { continuation.resume(returning: $0) }
            }
        }
        let stale = upgrade ? await preview() : await draw()
        #expect(stale == nil && widths.current == [390])
        #expect(try await server.designSnapshot(design.id).index.boards[path]?.w == 780)
        #expect(await preview() == nil)
        #expect(await draw()?.width == 50)
    }

    @Test func remoteStoreUpgradesOnlyTheSelectedCropAndRejectsAForeignToken() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let file = host.dir.appendingPathComponent("preview.png")
        try ThreadEventTests.solidPNG(width: 3000, height: 400).write(to: file)
        let specs = try JSONSerialization.data(withJSONObject: [["path": file.path, "crop": [500, 0, 2200, 300]]])
        let title = "Pick\n\nOptions:\n[\"A\",\"B\"]\n\nPictures:\n" + String(decoding: specs, as: UTF8.self)
        let data = try JSONSerialization.data(withJSONObject: ["type": "extension_ui_request", "id": "same", "method": "input",
                                                              "title": title, "placeholder": "Say anything"])
        let event = try JSONDecoder().decode(RPCEvent.self, from: data)
        let one = try await PiAgent.launch(on: host)
        let two = try await PiAgent.launch(on: host)
        for pi in [one, two] {
            _ = try await pi.ready()
            try await pi.thread { $0.handle(event) }
            _ = try await pi.snapshot { $0.dialogs.first?.pictures?.first?.previewToken != nil }
        }
        let tokenURL = host.dir.appendingPathComponent("token")
        let port = try host.server.startRemoteListener(port: 0, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient()
        defer { client.disconnect() }
        _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: "viewer")
        try await Self.checkViewer(client, one: one, two: two)
    }

    @MainActor private static func checkViewer(_ client: RemoteHostClient, one: PiAgent, two: PiAgent) async throws {
        let store = NativeThreadStore()
        let loop = Task { await store.run(request: { try await client.nativeThread(agentID: one.agent.id, request: $0) }) }
        defer { loop.cancel(); store.stop() }
        try await eventuallyOnMain("remote dialog") { store.ready && !store.dialogs.isEmpty }
        let dialog = try #require(store.dialogs.first)
        let option = try #require(NativeQuestionPrompt(dialog: dialog).options.first)
        #expect(option.picture?.width == 1600)
        let image = await store.questionPreview(dialogID: dialog.id, option: option)
        #expect(image?.width == 2200 && image?.height == 300)
        let other = try await two.snapshot()
        let foreign = NativeQuestionPreview(sessionID: other.piSessionID, generation: other.generation, dialogID: dialog.id,
                                             option: 1, token: try #require(option.picture?.previewToken))
        let refusal = try await client.nativeThread(agentID: two.agent.id, request: .questionPreview(foreign))
        #expect(refusal.failureCode == NativeImageCode.unknown)
    }

    @Test func onlyTheCurrentOptionCanStartOrContinueAPreview() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        let s = try await t.ready()
        let held = Locked<(@Sendable (QuestionPictureDrawn?) -> Void)?>(nil)
        let asked = Locked<[QuestionPictureSpec]>([])
        let thumbnail = try #require(QuestionPictures.prepare(ThreadEventTests.solidPNG(width: 40, height: 20), crop: nil, cssWidth: nil))
        t.queue.sync {
            t.state.drawQuestionPictures = { specs, done in
                var picture = thumbnail
                picture.source = QuestionPreviewSource(spec: specs[1]!, cssWidth: 20, digest: Data())
                done([2: picture])
            }
            t.state.drawQuestionPreview = { source, done in
                asked.withValue { $0.append(source.spec) }
                held.withValue { $0 = done }
            }
        }
        let event = try ThreadEventTests.pictureQuestion("pics")
        try await t.feed(event)
        let token = try #require(try await t.snapshot().dialogs.first?.pictures?.first?.previewToken)
        func request(_ option: Int = 2, offset: Int = 0, id: UUID? = nil, generation: String? = nil,
                     dialog: String = "pics", session: String? = nil) -> NativeThreadRequest {
            .questionPreview(.init(sessionID: session ?? s.piSessionID, generation: generation ?? s.generation,
                                   dialogID: dialog, option: option, token: id ?? token, offset: offset))
        }
        let valid = request()
        let denied = await withCheckedContinuation { continuation in
            t.queue.async { t.state.handle(valid, inputAuthorization: { false }) { continuation.resume(returning: $0) } }
        }
        guard case .failure = denied else { Issue.record("Unauthorized preview"); return }
        for bad in [request(0), request(1), request(Int.max), request(offset: -1), request(offset: Int.max),
                    request(offset: NativeImage.chunkBytes), request(id: UUID()), request(generation: "other"),
                    request(dialog: "other"), request(session: "other")] {
            guard case .failure = await t.request(bad) else { Issue.record("Invalid preview accepted"); return }
        }
        #expect(asked.current.isEmpty)
        let first = Task { await t.request(valid) }
        try await eventually("selected board only") { held.current != nil }
        #expect(asked.current == [QuestionPictureSpec(design: "d-1", board: "B.dc.html")])
        let larger = QuestionPictureDrawn(png: Data(repeating: 1, count: NativeImage.chunkBytes + 10), width: 80, height: 40, sha256: "")
        held.withValue { done in done?(larger); done = nil }
        guard case .imageChunk(let chunk) = await first.value,
              case .imageChunk(let last) = await t.request(request(offset: NativeImage.chunkBytes)) else {
            Issue.record("Missing preview chunks")
            return
        }
        #expect(chunk.data.count == NativeImage.chunkBytes && last.data.count == 10)
        #expect(asked.current.count == 1)
        let late = Task { await t.request(valid) }
        try await eventually("second read") { held.current != nil }
        try await t.feed(event)
        held.withValue { done in done?(larger); done = nil }
        guard case .failure = await late.value, case .failure = await t.request(request(offset: NativeImage.chunkBytes)) else {
            Issue.record("Reused dialog ID leaked a previous preview")
            return
        }
    }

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
        let source = try #require(drawn[1]?.source)
        func preview() async -> QuestionPictureDrawn? {
            await withCheckedContinuation { continuation in
                server.drawQuestionPreview(source, folders: [folder.path]) { continuation.resume(returning: $0) }
            }
        }
        #expect(await preview() != nil)
        try ThreadEventTests.solidPNG(width: 30, height: 30).write(to: folder.appendingPathComponent("shot.png"))
        #expect(await preview() == nil, "the same path now names different bytes")
        #expect(Set(drawn.keys) == [1], "only the file in the thread's folder; never the board elsewhere, nor a link to it")
    }
}
