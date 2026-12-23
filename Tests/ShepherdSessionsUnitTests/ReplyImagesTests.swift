import AppKit
import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// The images an agent's reply names by path: which file each source is, which the host refuses, and that only an assistant's own words name one.
@Suite("Reply images")
struct ReplyImagesTests {
    private static func png(side: Int = 8, bytes: Int = 0) throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        var data = try #require(rep.representation(using: .png, properties: [:]))
        if data.count < bytes { data.append(Data(count: bytes - data.count)) }
        return data
    }

    /// A scratch folder under the temporary directory, which is itself behind macOS's /var link.
    private static func scratch(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reply-images-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("work"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    private static func reply(_ text: String, role: String = "assistant") -> NativeThreadMessage {
        NativeThreadMessage(entryID: "\(role):1", role: role, blocks: [NativeThreadBlock(kind: .text, text: text)])
    }

    private static func named(_ text: String, role: String = "assistant", in directory: String) -> [NativeReplyImage] {
        var rows = [reply(text, role: role)]
        ReplyImages.name(in: &rows, directory: directory)
        return rows[0].blocks[0].replyImages ?? []
    }

    @Test(arguments: [
        ("shot.png", "/work/shot.png"),
        ("docs/my%20shot.png", "/work/docs/my shot.png"),
        ("./a/../shot.png", "/work/shot.png"),
        ("../other/shot.png", "/other/shot.png"),
        ("/tmp/a.png", "/tmp/a.png"),
        ("~/a.png", "/Users/dev/a.png"),
        ("file:///tmp/my%20a.png", "/tmp/my a.png"),
        ("file://localhost/tmp/a.png", "/tmp/a.png"),
        ("file://server/share/a.png", nil),
        ("https://example.com/a.png", nil),
        ("HTTP://example.com/a.png", nil),
        ("data:image/png;base64,AAAA", nil),
        ("a%00.png", nil),
    ] as [(String, String?)])
    func aSourceIsAFileOfTheThreadsMac(source: String, path: String?) {
        #expect(ReplyImages.path(source, directory: "/work", home: "/Users/dev") == path)
    }

    @Test func onlyImagesTheReplyDrawsAreFound() {
        let text = "Before ![inline](inline.png) after.\n\n![A](a.png)\n\n![A again](a.png)\n\n- item\n\n  ![B](b.png)\n\n> ![C](c.png)\n\n"
            + "~~~\n![Code](code.png)\n~~~\n\n<img src=\"d.png\" alt=\"D\">"
        #expect(ReplyImages.sources(in: text) == ["a.png", "b.png", "c.png", "d.png"])
        #expect(ReplyImages.mentioned(in: [RPCMessage(role: "assistant", content: [.text(text)])]))
        #expect(!ReplyImages.mentioned(in: [RPCMessage(role: "user", content: [.text(text)]), RPCMessage(role: "assistant", content: [.text("None")])]))
    }

    @Test func aReplysPictureIsNamedWithItsSizeAndNeverItsPath() throws {
        try Self.scratch { folder in
            let work = folder.appendingPathComponent("work").path
            try Self.png(side: 12).write(to: URL(fileURLWithPath: work + "/shot.png"))
            try Self.png(side: 9).write(to: folder.appendingPathComponent("outside.png"))
            let outside = folder.path + "/outside.png"
            let images = Self.named("![Shot](shot.png)\n\n![Out](\(outside))\n\n![Gone](gone.png)\n\n![Web](https://example.com/a.png)", in: work)
            #expect(images.map(\.source) == ["shot.png", outside], "a missing file and a web address stay chips")
            #expect(images.map(\.width) == [12, 9] && images.map(\.mimeType) == ["image/png", "image/png"])
            #expect(images.allSatisfy { ThreadImages.parse($0.imageID) != nil && !$0.imageID.contains("/") })
            #expect(Self.named("![Shot](shot.png)", role: "user", in: work).isEmpty, "a person's words name nothing")
            #expect(Self.named("![Shot](shot.png)", role: "toolResult", in: work).isEmpty, "nor a tool's")
            #expect(Self.named("![Shot](shot.png)", role: "custom", in: work).isEmpty)
        }
    }

    @Test func whatIsNotAPlainPictureIsRefused() throws {
        try Self.scratch { folder in
            let work = folder.appendingPathComponent("work").path
            func put(_ name: String, _ data: Data) throws { try data.write(to: URL(fileURLWithPath: work + "/" + name)) }
            let files = FileManager.default
            try put("real.png", try Self.png())
            try put("text.png", Data("not a picture".utf8))
            try put("vector.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8))
            try put("empty.png", Data())
            try put("large.png", try Self.png(bytes: ReplyImages.maxFileBytes + 1))
            try put("wide.png", try Self.png(side: 7200))
            try files.createSymbolicLink(atPath: work + "/link.png", withDestinationPath: work + "/real.png")
            try files.createDirectory(atPath: folder.path + "/kept", withIntermediateDirectories: true)
            try Self.png().write(to: folder.appendingPathComponent("kept/shot.png"))
            try files.createSymbolicLink(atPath: work + "/folder", withDestinationPath: folder.path + "/kept")
            try files.createDirectory(atPath: work + "/directory.png", withIntermediateDirectories: true)
            #expect(mkfifo(work + "/pipe.png", 0o600) == 0)
            #expect(ReplyImages.load("real.png", directory: work) != nil)
            for refused in ["text.png", "vector.svg", "empty.png", "large.png", "wide.png", "link.png", "folder/shot.png", "directory.png", "pipe.png",
                            "/dev/zero", "gone.png"] {
                #expect(ReplyImages.load(refused, directory: work) == nil, "\(refused)")
            }
        }
    }

    /// The person may keep the folder behind a link: that one is followed, by relative and by absolute paths.
    /// A Retina screenshot is often over the wire's limits: the host offers a smaller copy, the same one to the snapshot and the request.
    @Test func aPictureOverTheLimitsIsServedSmaller() throws {
        try Self.scratch { folder in
            let work = folder.appendingPathComponent("work").path
            let file = URL(fileURLWithPath: work + "/shot.png")
            try Self.png(side: 4200).write(to: file)
            let image = try #require(Self.named("![Shot](shot.png)", in: work).first)
            #expect(NativeImage.fitsPixelBound(width: image.width, height: image.height) && image.width == image.height && image.width >= 1000)
            #expect(image.byteCount <= NativeImage.maxBytes)
            let served = try #require(ReplyImages.load("shot.png", directory: work))
            #expect(ThreadImages.parse(image.imageID)?.hash == served.meta.hash && served.data.count == image.byteCount)

            try Self.png(side: 8, bytes: NativeImage.maxBytes + 1).write(to: file)
            let changed = try #require(ReplyImages.load("shot.png", directory: work))
            #expect(changed.meta.width == 8 && changed.data.count <= NativeImage.maxBytes, "a changed file is read again")
        }
    }

    @Test func aWorkingDirectoryBehindALinkStillServes() throws {
        try Self.scratch { folder in
            try Self.png().write(to: folder.appendingPathComponent("work/shot.png"))
            let link = folder.path + "/link"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "work")
            #expect(ReplyImages.load("shot.png", directory: link) != nil)
            #expect(ReplyImages.load(link + "/shot.png", directory: link) != nil)
            try FileManager.default.createSymbolicLink(atPath: folder.path + "/loop", withDestinationPath: "loop")
            #expect(ReplyImages.resolved(folder.path + "/loop") == nil)
        }
    }

    @Test func aHistoryReadLooksForABoundedNumberNewestFirst() throws {
        try Self.scratch { folder in
            let work = folder.appendingPathComponent("work").path
            try Self.png().write(to: URL(fileURLWithPath: work + "/old.png"))
            try Self.png().write(to: URL(fileURLWithPath: work + "/new.png"))
            let missing = (0..<ReplyImages.maxPerRead).map { "![x](gone\($0).png)" }.joined(separator: "\n\n")
            var rows = [Self.reply("![Old](old.png)"), Self.reply(missing), Self.reply("![New](new.png)")]
            ReplyImages.name(in: &rows, directory: work)
            #expect(rows[2].blocks[0].replyImages?.count == 1)
            #expect(rows[0].blocks[0].replyImages == nil)
        }
    }
}
