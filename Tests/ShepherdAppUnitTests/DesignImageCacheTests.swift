import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdApp

@MainActor
struct DesignImageCacheTests {
    @Test func designsShareOneBudgetAndVisibleBoardsSurviveEviction() throws {
        let image = DesignRenderImageTests.image(16, 16, noisy: false)
        let cost = DesignImageCache.cost(image)
        let cache = DesignImageCache(limit: cost * 2)
        let first = UUID(), second = UUID(), third = UUID()
        let path = try #require(DesignPath("Main.dc.html"))
        var evicted = false
        cache.onEvict[second] = { _ in evicted = true }
        cache.protect([path], in: first)
        cache.store(image, sha: "first", for: path, in: first)
        cache.store(image, sha: "second", for: path, in: second)
        cache.store(image, sha: "third", for: path, in: third)
        #expect(cache.bytes == cost * 2)
        #expect(cache.sha(path, in: first) == "first")
        #expect(cache.image(path, in: second) == nil && evicted)
        #expect(cache.sha(path, in: third) == "third", "Identical board names never alias across designs or hosts")
        cache.removeAll(in: first)
        #expect(cache.bytes == cost)
        #expect(cache.sha(path, in: third) == "third")
    }

    @Test(arguments: [false, true])
    func anEmptyLatestSnapshotKeepsItsRevisionFenceUntilTheDesignIsPruned(wasNonempty: Bool) throws {
        let id = DesignID(), path = try #require(DesignPath("Main.dc.html"))
        let old = DesignSnapshot(designID: id, revision: 1,
                                 index: DesignIndex(title: "Design", boards: [path: .init(x: 0, y: 0, w: 100, h: 100)], order: [path]),
                                 boards: [path: "old"])
        let empty = DesignSnapshot(designID: id, revision: 2, index: DesignIndex(title: "Design", boards: [:], order: []), boards: [:])
        let rasterizer = DesignRasterizer()
        let thumbnails = DesignThumbnails(rasterizer: rasterizer)
        if wasNonempty { thumbnails.update(id, snapshot: old) }
        thumbnails.update(id, snapshot: empty)
        thumbnails.prune(keeping: [id])
        thumbnails.update(id, snapshot: old)
        #expect(thumbnails.entries[id] == nil && thumbnails.image(id) == nil)
        #expect(rasterizer.pending == 0 && rasterizer.images.bytes == 0)
        thumbnails.prune(keeping: [])
        thumbnails.update(id, snapshot: old)
        #expect(thumbnails.entries[id]?.revision == 1, "Removing the design also removes its watermark")
    }

    @Test func hidingAnOversizedVisibleBoardReleasesItsProtection() throws {
        let image = DesignRenderImageTests.image(16, 16, noisy: false)
        let cache = DesignImageCache(limit: DesignImageCache.cost(image) - 1)
        let owner = UUID(), path = try #require(DesignPath("Main.dc.html"))
        cache.protect([path], in: owner)
        cache.store(image, sha: "drawing", for: path, in: owner)
        #expect(cache.count == 1)
        cache.protect([], in: owner)
        #expect(cache.bytes == 0 && cache.count == 0)
    }

    @Test func aPictureRemembersTheWidthItWasDrawnAtAndAWiderOneReplacesItWithoutAGap() throws {
        let narrow = DesignRenderImageTests.image(160, 100, noisy: false)
        let wide = DesignRenderImageTests.image(640, 400, noisy: false)
        let cache = DesignImageCache(limit: DesignImageCache.cost(wide) * 4)
        let owner = UUID(), path = try #require(DesignPath("Main.dc.html"))
        cache.protect([path], in: owner)
        cache.store(narrow, sha: "drawing", width: 160, for: path, in: owner)
        #expect(cache.width(path, in: owner) == 160 && cache.bytes == DesignImageCache.cost(narrow))
        cache.store(wide, sha: "drawing", width: 640, for: path, in: owner)
        #expect(cache.width(path, in: owner) == 640 && cache.image(path, in: owner)?.width == 640)
        #expect(cache.count == 1 && cache.bytes == DesignImageCache.cost(wide), "the narrower picture is given up, not kept beside it")
        cache.store(narrow, sha: "other", for: path, in: owner)
        #expect(cache.width(path, in: owner) == nil, "a picture not sized to a canvas has no width")
    }

    /// The point of sizing overview pictures: a canvas of hundreds of boards, every one on screen
    /// and so protected, fits its budget drawn for the zoom where whole boards would not.
    @Test func overviewPicturesOfAHundredsOfBoardsFitTheBudgetThatWholeBoardsExceed() throws {
        let boards = 400, boardWidth: CGFloat = 1280, boardHeight = 800, scale: CGFloat = 2
        let zoom: CGFloat = 0.06
        let pixels = BoardPictureTier.pixelWidth(boardWidth: boardWidth, zoom: zoom, scale: scale)
        let small = DesignRenderImageTests.image(pixels, pixels * boardHeight / Int(boardWidth), noisy: false)
        let whole = DesignRenderImageTests.image(Int(boardWidth * scale), Int(CGFloat(boardHeight) * scale), noisy: false)
        #expect(pixels == 320 && DesignImageCache.cost(small) * boards < DesignImageCache.budget)
        #expect(DesignImageCache.cost(whole) * boards > DesignImageCache.budget, "whole boards at 2x would not fit")

        let cache = DesignImageCache()
        let owner = UUID()
        let paths = try (0..<boards).map { try #require(DesignPath("Board\($0).dc.html")) }
        cache.protect(Set(paths), in: owner)
        for path in paths { cache.store(small, sha: "drawing", width: pixels, for: path, in: owner) }
        #expect(cache.count == boards, "every board on screen keeps its picture")
        #expect(cache.bytes == DesignImageCache.cost(small) * boards && cache.bytes < DesignImageCache.budget)
    }

    @Test func overBudgetOnlyBoardsOffScreenGoAndNeverTheOneThatJustStoredNorOneShown() throws {
        let image = DesignRenderImageTests.image(16, 16, noisy: false)
        let cost = DesignImageCache.cost(image)
        let cache = DesignImageCache(limit: cost * 3)
        let owner = UUID()
        let paths = try (0..<6).map { try #require(DesignPath("Board\($0).dc.html")) }
        var evicted: [DesignPath] = []
        cache.onEvict[owner] = { evicted.append($0) }
        cache.protect([paths[0], paths[1]], in: owner)
        for path in paths { cache.store(image, sha: "drawing", width: 16, for: path, in: owner) }
        #expect(cache.image(paths[0], in: owner) != nil && cache.image(paths[1], in: owner) != nil, "boards on screen never go blank")
        #expect(cache.image(paths[5], in: owner) != nil, "the picture that just landed stays")
        #expect(cache.bytes <= cost * 3 && evicted == [paths[2], paths[3], paths[4]], "\(evicted)")
        // A wider picture of a shown board lands over budget: it replaces its own, and takes only what is off screen.
        let wide = DesignRenderImageTests.image(32, 32, noisy: false)
        cache.store(wide, sha: "drawing", width: 32, for: paths[0], in: owner)
        #expect(cache.width(paths[0], in: owner) == 32 && cache.image(paths[1], in: owner) != nil)
        #expect(!evicted.contains(paths[0]) && !evicted.contains(paths[1]))
    }
}
