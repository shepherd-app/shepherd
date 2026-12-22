import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Screens for the pictures in a thread and its composer (GXImagesComposer, GXImagesSent, GXImagesReceived, GXImageViewer): a message
// the person sent with pictures, one the queue delivered, the agent's own, and the composer with pictures waiting. A made-up project
// ("acme-web"): the repo is public, so renders never show Shepherd's own paths or tasks.
enum ImageFixture {
    static let agent = AgentID(rawValue: "agent-acme-images")
    static let space = Space(id: SpaceID(rawValue: "space-acme-web"), name: "acme-web", path: "/Users/dev/acme-web")
    static let ref = FixtureData.ref(agent)

    /// A phone screen as a picture: a header bar, two fields, a rule and a button, on white.
    static func screenshot(width: Int = 390, height: Int = 844) -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(red: 0.86, green: 0.92, blue: 1, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill()
            context.fill(CGRect(x: 12, y: 12, width: size.width - 24, height: size.height - 24))
            UIColor(white: 0.1, alpha: 1).setFill()
            context.fill(CGRect(x: 28, y: 32, width: size.width * 0.4, height: 14))
            UIColor(white: 0.93, alpha: 1).setFill()
            context.fill(CGRect(x: 28, y: 72, width: size.width - 56, height: size.height * 0.07))
            context.fill(CGRect(x: 28, y: 72 + size.height * 0.09, width: size.width - 56, height: size.height * 0.07))
            UIColor(white: 0.85, alpha: 1).setFill()
            context.fill(CGRect(x: 28, y: 72 + size.height * 0.19, width: size.width * 0.5, height: 6))
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 28, y: size.height - 76, width: size.width - 56, height: 36))
        }
    }

    /// A chart as a picture: a line over a grid, wide.
    static func chart(width: Int = 1200, height: Int = 676) -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(white: 0.92, alpha: 1).setFill()
            for row in 1..<5 { context.fill(CGRect(x: 40, y: CGFloat(row) * size.height / 5, width: size.width - 80, height: 2)) }
            UIColor.systemOrange.setStroke()
            let path = UIBezierPath()
            path.lineWidth = 6
            let points: [CGFloat] = [0.8, 0.78, 0.8, 0.65, 0.55, 0.35, 0.42, 0.2]
            for (index, value) in points.enumerated() {
                let point = CGPoint(x: 40 + CGFloat(index) * (size.width - 80) / CGFloat(points.count - 1), y: value * size.height)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.stroke()
        }
    }

    /// The pictures a host holds, by the id its snapshot names them with.
    static let held: [String: (data: Data, width: Int, height: Int)] = [
        "user:1|0|aaaaaaaaaaaaaaaa": (screenshot(), 390, 844),
        "user:3|0|bbbbbbbbbbbbbbbb": (screenshot(width: 390, height: 600), 390, 600),
        "user:3|1|cccccccccccccccc": (chart(width: 800, height: 450), 800, 450),
        "user:5|0|dddddddddddddddd": (screenshot(), 390, 844),
        "user:5|1|eeeeeeeeeeeeeeee": (chart(width: 800, height: 450), 800, 450),
        "agent:7|0|ffffffffffffffff": (chart(), 1200, 676),
        "agent:7|1|1111111111111111": (chart(width: 1200, height: 500), 1200, 500),
        "reply|a2|0|2222222222222222": (chart(), 1200, 676),
        "reply|a2|1|3333333333333333": (screenshot(), 390, 844),
    ]

    /// A thread whose reply shows files by path: a wide and a tall picture the host serves, then one that is gone and one on the web, which
    /// stay chips.
    static func reply(served: Bool = true) -> NativeThreadSnapshot {
        typealias F = FixtureData
        let wide = "/private/tmp/acme-web/refund-rate.png", tall = "shots/checkout%20after.png"
        var reply = F.assistant("a2", """
        The refund rate is back to normal, and the pay button stays put.

        ![Refund rate, last 7 days](\(wide))

        The checkout after the fix:

        ![Checkout, keyboard open](\(tall))

        I removed the first capture, and the build badge is on the web:

        ![Checkout, before](shots/before.png)

        ![Build status](https://ci.example.com/acme-web/badge.png)

        Both screens match the design now.
        """, at: 130_000)
        if served {
            reply.blocks[0].replyImages = [(wide, "reply|a2|0|2222222222222222"), (tall, "reply|a2|1|3333333333333333")].map { source, id in
                let file = held[id]!
                return NativeReplyImage(source: source, imageID: id, mimeType: "image/png", width: file.width, height: file.height, byteCount: file.data.count)
            }
        }
        var snapshot = F.snapshot([message("user:1", "Show me both screens once they're fixed.", images: [], at: 100_000), reply])
        snapshot.supportedActions = ["send", "abort", "answer", "queue", "setModel", "setThinking", "sendImages", "images"] + (served ? ["replyImages"] : [])
        snapshot.stats = NativeThreadStats(contextTokens: 42_300, contextWindow: 200_000)
        return snapshot
    }

    static func block(_ id: String) -> NativeThreadBlock {
        let held = held[id]!
        return NativeThreadBlock(kind: .unsupportedImage, text: "[Image]", imageID: id, mimeType: "image/png", width: held.width,
                                 height: held.height, byteCount: held.data.count)
    }

    private static func message(_ id: String, _ text: String, images: [String], at offset: Double,
                                origin: NativeMessageOrigin? = nil) -> NativeThreadMessage {
        var blocks = images.map(block)
        if !text.isEmpty { blocks.append(NativeThreadBlock(kind: .text, text: text)) }
        return NativeThreadMessage(entryID: id, role: "user", blocks: blocks, timestamp: FixtureData.start + offset, origin: origin)
    }

    /// The thread: a message with one screenshot, a reply, a message with two, one the queue delivered (a part with a picture each),
    /// and the agent's own two pictures.
    static func thread(received: Bool = false) -> NativeThreadSnapshot {
        typealias F = FixtureData
        let first = FixtureData.start + 100_000
        var messages: [NativeThreadMessage] = [
            message("user:1", "The pay button jumps when the keyboard opens.", images: ["user:1|0|aaaaaaaaaaaaaaaa"], at: 100_000),
            F.assistant("a2", "I see it: the keyboard inset is applied twice. I'll fix it.", at: 130_000),
            message("user:3", "Both screens are from an iPhone 15 mini.", images: ["user:3|0|bbbbbbbbbbbbbbbb", "user:3|1|cccccccccccccccc"], at: 160_000),
            F.assistant("a4", "Thanks. The second one shows the table cut off at the right edge.", at: 190_000),
            message("user:5", "One more\nAnd the chart", images: ["user:5|0|dddddddddddddddd", "user:5|1|eeeeeeeeeeeeeeee"], at: 220_000,
                    origin: .queue(parts: [NativeQueuePart(text: "One more", sentAt: first + 120_000, images: 1),
                                           NativeQueuePart(text: "And the chart", sentAt: first + 125_000, images: 1)])),
        ]
        if received {
            var reply = F.assistant("a6", "Refunds doubled on Tuesday because the retry job re-sent webhooks. Here is the daily rate and the log.", at: 250_000)
            reply.blocks.append(block("agent:7|0|ffffffffffffffff"))
            reply.blocks.append(block("agent:7|1|1111111111111111"))
            messages.append(reply)
        } else {
            messages.append(F.assistant("a6", "Got both. I'll look at the table next.", at: 250_000))
        }
        var snapshot = F.snapshot(messages)
        snapshot.supportedActions = ["send", "abort", "answer", "queue", "setModel", "setThinking", "sendImages", "images"]
        snapshot.stats = NativeThreadStats(contextTokens: 42_300, contextWindow: 200_000)
        return snapshot
    }

    /// What a host answers a request for one of `held`'s pictures with: its bytes in the protocol's pieces.
    static func serve(_ request: RemoteRequest, held: @Sendable (String) -> Data?) -> RemoteReply? {
        guard case .nativeThread(let id, _, .image(_, let imageID, let offset)) = request else { return nil }
        guard let data = held(imageID) else { return .nativeThread(id: id, result: .failure(code: NativeImageCode.unknown, message: "No such image.")) }
        let end = min(data.count, offset + NativeImage.chunkBytes)
        return .nativeThread(id: id, result: .imageChunk(value: NativeImageChunk(imageID: imageID, mimeType: "image/png", totalBytes: data.count,
                                                                          offset: offset, data: data.subdata(in: offset..<end))))
    }

    static func hosts(received: Bool = false) -> [FixtureHostData] { hosts(showing: thread(received: received)) }

    static func hosts(showing thread: NativeThreadSnapshot) -> [FixtureHostData] {
        let agentState = FixtureData.agent(agent, "Fix pay button jump on iPhone", .idle, space: space)
        var host = FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState(spaces: [space], agents: [agentState]),
                                   threads: [agent: thread])
        host.models = ["anthropic/claude-opus", "anthropic/claude-sonnet"]
        host.reply = { request in serve(request) { held[$0]?.data } }
        return [host]
    }
}

extension FixtureCatalog {
    /// The pictures in a thread (S6 on the Mac, GXImagesSent / GXImagesReceived): the sent ones in their bubbles, the queue's, then the
    /// agent's own. `images-composer` adds the composer with two pictures waiting (GXImagesComposer).
    static var threadImages: [FixtureScreen] {
        func settled(_ app: MobileApp) async {
            let store = app.threads.store(for: ImageFixture.ref)
            await FixtureWindows.wait("the thread", seconds: 20) { !store.rows.isEmpty }
        }
        return [
            FixtureScreen(name: "images-sent", hosts: ImageFixture.hosts(), routes: [.thread(ImageFixture.ref)], prepare: { app in
                await settled(app)
            }),
            FixtureScreen(name: "images-received", hosts: ImageFixture.hosts(received: true), routes: [.thread(ImageFixture.ref)], prepare: { app in
                await settled(app)
            }),
            // The files a reply shows by path: pictures from a host that serves them, chips from an older one.
            FixtureScreen(name: "images-reply", hosts: ImageFixture.hosts(showing: ImageFixture.reply()), routes: [.thread(ImageFixture.ref)], prepare: { app in
                await settled(app)
            }),
            FixtureScreen(name: "images-reply-older-host", hosts: ImageFixture.hosts(showing: ImageFixture.reply(served: false)), routes: [.thread(ImageFixture.ref)], prepare: { app in
                await settled(app)
            }),
            // The same thread on a host that takes a send, pictures and all, and serves them back: attach, send, open (UIFlows/ImageFlows.swift).
            FixtureScreen(name: "flow-images", hosts: ThreadFlowHost.hosts(agent: ImageFixture.agent, base: ImageFixture.thread(), streams: false,
                                                                          extra: ImageFixture.hosts()),
                          routes: [.thread(ImageFixture.ref)]),
            FixtureScreen(name: "images-composer", hosts: ImageFixture.hosts(), routes: [.thread(ImageFixture.ref)], prepare: { app in
                await settled(app)
                let store = app.threads.store(for: ImageFixture.ref)
                store.draft = "Here it is on the mini and the Pro Max."
                let state = ComposerStates.shared.state(for: ImageFixture.ref)
                await state.attach([(ImageFixture.screenshot(), "after-mini.png"), (ImageFixture.chart(width: 800, height: 450), "after-promax-checkout-keyboard-open-final.png")])
            }, verify: { _ in
                FixtureCheck.report("FIXTURE CHECK \(ComposerStates.shared.state(for: ImageFixture.ref).attachments.count == 2 ? "ok" : "FAILED"): two pictures wait in the composer")
            }),
        ]
    }
}
