import Foundation
import UIKit
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The open iPhone Duo's thread on a branch behind its base, the sidebar hidden: it has the whole width, and the side pane's button
// floats the details card. Run posed (`run-simulator.sh -f open`); on an iPad the same screens show the docked card.
// `-open` presses the button and `-shut` presses it twice, checking the thread kept its scroll view and draft. `-long` is a
// thread that scrolls and `-sidebar` keeps the sidebar (half open, `-f book`, the thread's narrow half); `DetailsInspectorFlows`
// taps through both.
extension FixtureCatalog {
    static var duoInspector: [FixtureScreen] {
        let ref = FixtureData.ref(FixtureData.preview)
        let tapped = [("long", NavigationSplitViewVisibility.detailOnly), ("sidebar", .all)].map { name, columns in
            FixtureScreen(name: "duo-inspector-\(name)", hosts: DuoInspectorFixture.hosts(changed: true, over: DuoInspectorFixture.long()),
                          routes: [.thread(ref)], prepare: { app in app.navigator.padColumns = columns })
        }
        return tapped + [false, true].flatMap { changed in
            [0, 1, 2].map { presses in
                let name = "duo-inspector\(changed ? "-changes" : "")\(["", "-open", "-shut"][presses])"
                return FixtureScreen(name: name, hosts: DuoInspectorFixture.hosts(changed: changed), routes: [.thread(ref)],
                                     prepare: { app in await DuoInspectorFixture.run(app, ref: ref, changed: changed, presses: presses) },
                                     setup: { SidebarAutomationsCheck.enableAccessibility() })
            }
        }
    }
}

@MainActor
enum DuoInspectorFixture {
    static let draft = "Also check the empty state"

    /// The long thread, on a host that also answers for the Changes the card opens.
    static func long() -> [FixtureHostData] {
        var hosts = TailFixture.hosts()
        let (thread, changes) = (hosts[0].reply, ReviewFixture.hosts()[0].reply)
        hosts[0].reply = { request in changes?(request) ?? thread?(request) }
        return hosts
    }

    static func hosts(changed: Bool, over base: [FixtureHostData] = FixtureData.hosts()) -> [FixtureHostData] {
        var hosts = base
        if let index = hosts[0].state.agents.firstIndex(where: { $0.id == FixtureData.preview }) {
            hosts[0].state.agents[index].worktreeBranch = nil
            hosts[0].state.agents[index].worktreeBase = "origin/nightly"
            hosts[0].state.agents[index].checkout = AgentCheckout(branch: "nightly", changedFiles: changed ? 2 : 0)
        }
        let status = RemoteBranchStatus(base: "nightly", behind: 63, additions: changed ? 33 : 0, deletions: changed ? 11 : 0, pull: nil,
                                        sync: nil)
        let reply = hosts[0].reply
        hosts[0].reply = { request in
            if case .agentQuery(let id, FixtureData.preview, .branchStatus) = request {
                return .agentResult(id: id, result: .branchStatus(status))
            }
            return reply?(request)
        }
        return hosts
    }

    static func run(_ app: MobileApp, ref: AgentRef, changed: Bool, presses: Int) async {
        await FixtureCheck.wait("the branch status", seconds: 20) { BranchStatusStore.of(ref).status != nil }
        app.navigator.padColumns = .detailOnly
        try? await Task.sleep(for: .seconds(2))
        guard app.navigator.hingeClosed == false else { return FixtureCheck.report("FIXTURE CHECK ok: no inspector off the open Duo") }
        let button = element("Show thread details")
        TriggerFlowCheck.check(button != nil, "the side pane button offers the thread's details")
        TriggerFlowCheck.check((button?.accessibilityValue == "Has file changes") == changed,
                               "the button marks file changes, and never new commits alone")
        TriggerFlowCheck.check(element("Update") == nil, "no card stands over the thread")
        guard presses > 0 else { return }
        app.threads.store(for: ref).draft = draft
        let scroll = FollowFixture.threadScrollView()
        let offset = scroll?.contentOffset
        await FixturePress.press(anyOf: ["Show thread details"], "the card opens") { element("Update") != nil }
        if presses == 2 {
            // Lit while the card is out, so `FixturePress` (which leaves selected controls alone) is not the one to press it.
            TriggerFlowCheck.check(element("Hide thread details")?.accessibilityActivate() == true, "the button is still there to press")
            await FixtureCheck.wait("the card closes", seconds: 12) { element("Update") == nil }
        }
        try? await Task.sleep(for: .seconds(1))
        TriggerFlowCheck.check(FollowFixture.threadScrollView() === scroll && scroll?.contentOffset == offset,
                               "the transcript stays mounted where it was")
        TriggerFlowCheck.check(app.threads.store(for: ref).draft == draft, "the draft stays")
    }

    private static func element(_ label: String) -> NSObject? {
        SidebarAutomationsCheck.all.first { $0.accessibilityLabel == label }
    }
}
