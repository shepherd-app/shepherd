import Testing
import ShepherdRemote

@Suite("Automatic thread history")
@MainActor
struct HistoryPagingTests {
    @Test func aVisibleTopLoadsOnePageAndNeverSpinsOnAnUnchangedCursor() {
        let paging = NativeHistoryPaging()
        func request(_ cursor: String? = "a", session: String = "s", enabled: Bool = true) -> Bool {
            paging.takeRequest(session: session, cursor: cursor, enabled: enabled)
        }
        #expect(!request())
        paging.visible = true
        #expect(!request(enabled: false))
        #expect(request())
        #expect(!request("b"))
        paging.visible = false
        paging.visible = true
        #expect(!request("b"), "layout alone cannot start another page")
        paging.visible = false
        paging.beginScroll()
        paging.visible = true
        #expect(!request())
        #expect(request("b"))
        #expect(request("b", session: "another-session"))
        paging.visible = false
        paging.visible = true
        #expect(!request(nil, session: "another-session"))
    }

    @Test func anUpwardGestureTakesOneMorePageOnceTheLastHasLandedAndLeftTheTopInView() {
        let paging = NativeHistoryPaging()
        func request(_ cursor: String) -> Bool { paging.takeRequest(session: "s", cursor: cursor, enabled: true) }
        paging.visible = true
        #expect(request("a"))
        paging.beginGesture()
        #expect(!paging.scrolledUp(), "the page is still out, or it failed")
        #expect(!request("b"), "landing alone does not start another page")
        #expect(paging.scrolledUp())
        #expect(request("b"))
        #expect(!request("c"))
        #expect(!paging.scrolledUp(), "one page for each gesture")
        paging.beginGesture()
        #expect(paging.scrolledUp())
        #expect(request("c"))
        #expect(!request("d"))
        paging.visible = false
        paging.beginGesture()
        #expect(!paging.scrolledUp())
    }

    @Test func wheelTicksCloseTogetherAreOneGestureAndTakeOnePage() {
        let paging = NativeHistoryPaging()
        func request(_ cursor: String) -> Bool { paging.takeRequest(session: "s", cursor: cursor, enabled: true) }
        let start = ContinuousClock.now
        func tick(_ milliseconds: Int, upward: Bool = true) -> Bool {
            paging.wheelTick(upward: upward, at: start.advanced(by: .milliseconds(milliseconds)))
        }
        paging.visible = true
        #expect(request("a"))
        #expect(!tick(0), "the page is still out")
        #expect(!request("b"))
        #expect(!tick(100), "it landed, but this is the flick that took it")
        #expect(!tick(400), "300 ms after the last tick is the same flick")
        #expect(!tick(1000, upward: false))
        #expect(tick(1100), "the next gesture's first upward tick")
        #expect(!tick(1200))
        #expect(!request("b"), "nothing is asked until the gesture ends")
        #expect(paging.scrolledUp())
        #expect(request("b"))
    }

    @Test func aShortThreadFillsItsWindowUpToACapWithoutRetryingACursor() {
        let paging = NativeHistoryPaging()
        func fill(_ cursor: String?, session: String = "s", enabled: Bool = true) -> Bool {
            paging.takeFill(session: session, cursor: cursor, enabled: enabled)
        }
        #expect(!fill("0", enabled: false))
        #expect(!fill(nil))
        #expect(fill("0"), "the top need not have been reported visible")
        #expect(!fill("0"), "a failed page is not retried")
        for page in 1..<NativeHistoryPaging.fillLimit { #expect(fill("\(page)")) }
        #expect(!fill("past the cap"))
        #expect(fill("0", session: "another-session"))
        paging.visible = true
        #expect(paging.takeRequest(session: "another-session", cursor: "1", enabled: true), "filling does not spend the visit")
    }

    @Test func aFillThatMadeNoProgressLeavesThePageToTheReadersVisit() {
        let paging = NativeHistoryPaging()
        #expect(paging.takeFill(session: "s", cursor: "a", enabled: true))
        #expect(!paging.takeFill(session: "s", cursor: "a", enabled: true))
        paging.visible = true
        #expect(paging.takeRequest(session: "s", cursor: "a", enabled: true))
    }

    @Test func aFillThatMadeNoProgressIsTriedAgainWhenTheThreadIsShownAgain() {
        let paging = NativeHistoryPaging()
        func fill(_ cursor: String) -> Bool { paging.takeFill(session: "s", cursor: cursor, enabled: true) }
        // Interrupted more often than the cap allows: none of those tries counts.
        for _ in 0...NativeHistoryPaging.fillLimit {
            #expect(fill("a"))
            #expect(!fill("a"), "nothing retries it while the thread stays as it is")
            paging.shownAgain(cursor: "a")
        }
        for page in 1...NativeHistoryPaging.fillLimit { #expect(fill("\(page)")) }
        // The last one landed, so it stays counted.
        paging.shownAgain(cursor: "older")
        #expect(!fill("older"))
    }

    @Test func reconnectsStopRetryingAFillThatKeepsGettingNothing() {
        let paging = NativeHistoryPaging()
        func fill(_ cursor: String, session: String = "s") -> Bool {
            paging.takeFill(session: session, cursor: cursor, enabled: true)
        }
        /// `cursor` was just asked for and lost: how many reconnects in a row get it asked again.
        func retries(_ cursor: String) -> Int {
            var count = 0
            while count <= NativeHistoryPaging.lostFillLimit {
                paging.retryFill(cursor: cursor)
                guard fill(cursor) else { break }
                count += 1
            }
            return count
        }
        let bound = NativeHistoryPaging.lostFillLimit - 1
        #expect(fill("a"))
        #expect(retries("a") == bound)
        paging.retryFill(cursor: "a")
        #expect(!fill("a"), "later reconnects stay refused")
        paging.shownAgain(cursor: "a")
        #expect(fill("a"))
        #expect(retries("a") == bound, "a person showing the thread starts the count over")
        // A try that landed moves the cursor, which has its own count.
        #expect(fill("b"))
        #expect(retries("b") == bound)
        #expect(fill("b", session: "another-session"))
        paging.retryFill(cursor: "b")
        #expect(fill("b", session: "another-session"))
    }

    @Test func onlyContentInsideTheFollowBandCannotDetach() {
        func probe(_ content: Double, container: Double = 500) -> Bool {
            NativeScrollProbe(content: content, offset: 0, container: container, insetTop: 0, insetBottom: 0).cannotDetach
        }
        #expect(!probe(0))
        #expect(!probe(200, container: 0))
        #expect(probe(200))
        #expect(probe(500 + NativeScrollFollower.threshold))
        #expect(!probe(501 + NativeScrollFollower.threshold))
    }

    @Test func navigationBeforeTheDeferredSendLandingCancelsIt() {
        var follower = NativeScrollFollower()
        follower.sent(queued: false)
        // The view leaves this pending until after its layout yield. Navigation can cancel it.
        #expect(follower.awaitingSentTurn)
        follower.beginJump()
        let shouldLand = follower.userTurnArrived()
        #expect(!shouldLand)
        #expect(!follower.sticky)
    }
}
