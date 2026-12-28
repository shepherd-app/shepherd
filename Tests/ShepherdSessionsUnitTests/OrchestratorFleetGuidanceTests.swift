import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Review guidance keeps a worker while the live PR lookup verifies its pin
/// (`FleetDispatch.reviewIdentityHolds`): the same open PR, branch and SHA survive checks-only
/// updates, while a changed identity, a merge, or a close never does.
@Suite("Orchestrator Fleet guidance")
struct OrchestratorFleetGuidanceTests {
    static func pin(checks: OrchestratorPullRequest.Checks? = .passed,
                    availability: OrchestratorPullRequest.Availability? = .open) -> OrchestratorPullRequest {
        OrchestratorPullRequest(number: 7, url: "https://github.com/acme/web/pull/7", merged: false,
                                head: "abc123", checks: checks, availability: availability)
    }

    @Test func identicalLookupHolds() {
        #expect(FleetDispatch.reviewIdentityHolds(current: Self.pin(), pinned: Self.pin()))
    }

    @Test func checksOnlyUpdatesHold() {
        for checks: OrchestratorPullRequest.Checks? in [.pending, .failed, .passed, .skipped, .absent, nil] {
            var current = Self.pin()
            current.checks = checks
            #expect(FleetDispatch.reviewIdentityHolds(current: current, pinned: Self.pin()), "\(String(describing: checks))")
        }
    }

    @Test func availabilityGapsHoldButCloseReleases() {
        var gap = Self.pin()
        gap.availability = nil
        #expect(FleetDispatch.reviewIdentityHolds(current: gap, pinned: Self.pin()))
        var draft = Self.pin()
        draft.availability = .draft
        #expect(FleetDispatch.reviewIdentityHolds(current: draft, pinned: Self.pin()))
        for availability: OrchestratorPullRequest.Availability? in [.closed] {
            var closedCurrent = Self.pin()
            closedCurrent.availability = availability
            #expect(!FleetDispatch.reviewIdentityHolds(current: closedCurrent, pinned: Self.pin()))
            #expect(!FleetDispatch.reviewIdentityHolds(current: Self.pin(), pinned: closedCurrent))
        }
    }

    @Test func changedIdentityReleases() {
        var head = Self.pin()
        head.head = "def456"
        #expect(!FleetDispatch.reviewIdentityHolds(current: head, pinned: Self.pin()))
        var number = Self.pin()
        number.number = 8
        #expect(!FleetDispatch.reviewIdentityHolds(current: number, pinned: Self.pin()))
        var url = Self.pin()
        url.url = "https://github.com/acme/web/pull/8"
        #expect(!FleetDispatch.reviewIdentityHolds(current: url, pinned: Self.pin()))
        var merged = Self.pin()
        merged.merged = true
        #expect(!FleetDispatch.reviewIdentityHolds(current: merged, pinned: Self.pin()))
        #expect(!FleetDispatch.reviewIdentityHolds(current: Self.pin(), pinned: merged))
    }
}
