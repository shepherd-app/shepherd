import Foundation
import ShepherdCore
import ShepherdSidebar
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// Only synthetic state and offscreen rows: no session server, checkout, or GitHub.
@Suite(.serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel))
@MainActor
struct OrchestratorSidebarPreviewTests {
    @Test func reviewStages() async throws {
        let now = Date(timeIntervalSince1970: 1)
        let space = SpaceID()
        var lead = Agent(name: "Release", spaceID: space, tabID: TabID(), paneID: PaneID(), status: .done)
        var record = OrchestratorLead()
        var children: [Agent] = []
        var links: [AgentID: SidebarPullRequest] = [:]
        for name in ["Search", "Menu", "Layout", "Forms", "Settings", "Tabs", "Read search"] {
            let reviewing = name == "Read search"
            let id = try record.add(.init(title: name, brief: "Work", spaceID: space, reviews: reviewing ? 1 : nil), at: now)
            var child = Agent(name: name, spaceID: space, tabID: TabID(), paneID: PaneID(), status: reviewing ? .working : .done)
            child.startedBy = StartedBy(agentID: lead.id, agentTitle: lead.name, at: Double(id), depth: 1)
            children.append(child)
            _ = record.claim(id, thread: child.id, branch: name, at: now)
            _ = record.started(id, thread: child.id, model: nil)
            guard !reviewing else { continue }
            let number = 1450 + id
            let pull = OrchestratorPullRequest(number: number, url: name, merged: id == 6, head: "abc", checks: .passed, availability: .open)
            record.turnEnded(child.id, text: "Opened", pullRequest: pull, at: now)
            if id <= 3 {
                links[child.id] = SidebarPullRequest(badge: .init("#\(number)", color: .sh.running), line: "Pull request #\(number)")
            }
        }
        for (id, action) in [(3, OrchestratorReviewMark.Action.changesRequested), (4, .verifying), (5, .readyToMerge)] {
            try record.markReview(id, head: "abc", action: action, evidence: "Review", proof: .github, at: now)
        }
        lead.orchestrator = record
        let source = SidebarSource(local: ShepherdState(agents: [lead] + children), pullRequests: links)
        let rows = SidebarDerivation.lists(source).orchestrators
        #expect(rows.compactMap { $0.displayedSubtitle?.text } == [
            "1 changes requested", "Reviewing", "Awaiting review", "Changes requested",
            "Verifying · #1454", "Ready to merge · #1455", "Merged · #1456"
        ])
        for width in [AppLayout.sidebarMinWidth, AppLayout.sidebarDefaultWidth] {
            try await Preview.renderMatrix("sidebar-review-\(Int(width))", size: CGSize(width: width, height: 380)) {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        SHSidebarRow(row.title, leading: row.leading, accessory: row.accessory, badge: row.pullRequest,
                                     elbow: row.fleetNested, subtitle: row.displayedSubtitle, context: row.context,
                                     continuesBranch: row.continuesBranch)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color.sh.bgWindow)
            }
        }
    }
}
