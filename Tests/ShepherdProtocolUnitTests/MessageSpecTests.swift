import Foundation
@testable import ShepherdProtocol
import Testing

struct MessageSpecTests {
    @Test func everyKindHasARow() {
        for kind in RemoteRequest.Kind.allCases {
            #expect(MessageSpec.table[kind] != nil, "MessageSpec.table needs a row for \(kind)")
        }
    }

    /// A kind with no row has no spec, so the host refuses it instead of serving it as `authenticated`.
    @Test func missingRowFailsClosed() {
        #expect(MessageSpec.spec(for: .stateFetch, in: [:]) == nil)
        #expect(MessageSpec.spec(for: .stateFetch) != nil)
    }

    @Test func transcriptSnapshotUsesTheAuthenticatedNativeThreadRow() throws {
        let request = RemoteRequest.nativeThread(id: 1, agentID: .init(rawValue: "agent"), request: .transcriptSnapshot())
        #expect(request.kind == .nativeThread)
        let spec = try #require(MessageSpec.spec(for: request.kind))
        #expect(spec.access == .authenticated)
        // The route checks the host's transcript offer only for this payload, not for all nativeThread requests.
        #expect(spec.requires == nil)
    }

    @Test func authorizationClassOfTheRefusalFamilies() {
        func access(_ kind: RemoteRequest.Kind) -> MessageSpec.Access? { MessageSpec.spec(for: kind)?.access }
        for kind in [RemoteRequest.Kind.fleetIdentify, .fleetPair, .fleetPairDevice] { #expect(access(kind) == .beforeHello) }
        #expect(access(.hello) == .hello)
        #expect(access(.fleetPeerAnswer) == .fleetPeer(refusal: "Only a Mac in the fleet answers a call."))
        for kind in [RemoteRequest.Kind.drain, .terminalFlow, .hostUpdateGate, .focusThread, .projectExecutors, .startThread, .spaceAction, .projectRequest] {
            guard case .localOnly = access(kind) else { Issue.record("\(kind) is local only"); continue }
        }
        // A paired device or this Mac's own app may change its host's spaces, a Mac in the fleet may not.
        if case .notFleetPeer = access(.spaceLifecycle) {} else { Issue.record("spaceLifecycle is for a device, never a fleet peer") }
        if case .notFleetPeer = access(.spaceIcon) {} else { Issue.record("spaceIcon is for a device, never a fleet peer") }
        #expect(access(.assignmentGrant) == .localOnly(refusal: "Only this Mac can change assignment grants."))
        #expect(access(.assignmentAccess) == .notFleetPeer(refusal: "Device access only."))
        #expect(access(.assignmentControl) == .notFleetPeer(refusal: "Device control only."))
        // Everything else is served to any authenticated connection.
        let special: Set<RemoteRequest.Kind> = [.fleetIdentify, .fleetPair, .fleetPairDevice, .hello, .fleetPeerAnswer,
                                                .drain, .terminalFlow, .hostUpdateGate, .focusThread, .projectExecutors, .startThread, .spaceAction, .spaceLifecycle, .spaceIcon, .assignmentControl, .assignmentGrant, .assignmentAccess, .projectRequest]
        for kind in Set(RemoteRequest.Kind.allCases).subtracting(special) { #expect(access(kind) == .authenticated) }
    }

    @Test func capabilityRequirementsOfTheRefusalFamilies() {
        func requirement(_ kind: RemoteRequest.Kind) -> MessageSpec.Requirement? { MessageSpec.spec(for: kind)?.requires }
        #expect(requirement(.pushRegistration)?.capability.rawValue == "push.notifications.v1")
        #expect(requirement(.pushUnregister)?.capability.rawValue == "push.notifications.v1")
        #expect(requirement(.nativeThreadSubscribe)?.capability.rawValue == "native.revisions.v1")
        #expect(requirement(.fleetDigest)?.capability.rawValue == "native.fleetDigest.v1")
        #expect(requirement(.nativeThreadPull)?.capability.rawValue == "native.thread.delta.v1")
        for kind in [RemoteRequest.Kind.pushRegistration, .pushUnregister, .nativeThreadPull, .nativeThreadSubscribe, .fleetDigest] {
            #expect(requirement(kind)?.negotiated == true)
        }
        #expect(requirement(.terminalFlow)?.capability.rawValue == "terminal.flow.v1")
        #expect(requirement(.terminalFlow)?.negotiated == true)
        #expect(requirement(.logicalProjects)?.capability.rawValue == "logicalProjects.v1")
        #expect(requirement(.logicalProjects)?.negotiated == false)
        #expect(requirement(.orchestrators)?.capability.rawValue == "orchestrators.v2")
        #expect(requirement(.orchestrators)?.negotiated == false)
        #expect(requirement(.assignmentControl)?.capability.rawValue == "orchestrators.assignment.control.v1")
        #expect(requirement(.assignmentControl)?.negotiated == true)
        #expect(requirement(.spaceLifecycle)?.capability.rawValue == "spaces.lifecycle.v1")
        #expect(requirement(.spaceLifecycle)?.negotiated == false)
        #expect(requirement(.hostSettings)?.capability == .hostSettings)
        #expect(requirement(.hostSettings)?.negotiated == false)
    }
}
