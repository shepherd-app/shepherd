import Foundation
import UserNotifications
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Run with run-push.sh: injected HTTP, memory credentials, no APNs or permission requests.
@main
struct PushTests {
    @MainActor static func main() async throws {
        let hostID = UUID(), agentID = UUID(), eventID = UUID()
        let payload = PushPayload.from(["shepherd": ["hostID": hostID.uuidString,
            "agentID": agentID.uuidString, "eventID": eventID.uuidString, "kind": "done"]])!
        assert(payload.agentRef == AgentRef(host: hostID, agent: AgentID(rawValue: agentID.uuidString.lowercased())))
        assert(PushPayload.from(["shepherd": ["hostID": hostID.uuidString, "agentID": 3,
            "eventID": eventID.uuidString, "kind": "done"]]) == nil)
        assert(PushPayload.from(["shepherd": ["hostID": hostID.uuidString, "agentID": agentID.uuidString,
            "eventID": "bad", "kind": "done"]]) == nil)

        // Each action opens its own screen.
        var tapped = payload
        assert(tapped.destination == .thread && PushRouter.route(tapped) == .thread(payload.agentRef!))
        tapped.destination = .changes
        assert(PushRouter.route(tapped) == .review(.changes(payload.agentRef!, file: nil)))
        // An opened push swaps in its own buttons: a question's options before Reply… and Open.
        assert(PushButtons.actions(kind: "needsAnswer", options: ["order_id", "payment_id"])?.map(\.identifier)
               == ["option:0", "option:1", "reply", "open"])
        assert(PushButtons.actions(kind: "error", options: nil) == nil)
        // An automation run that never started opens its automation.
        let automationID = UUID().uuidString.lowercased()
        var automationPush = PushPayload.from(["shepherd": ["hostID": hostID.uuidString, "agentID": automationID,
            "eventID": eventID.uuidString, "kind": "error"]])!
        automationPush.destination = .automation(automationID)
        assert(PushRouter.route(automationPush) == .automations(.detail(host: hostID, automation: AutomationID(rawValue: automationID))))
        // A loop's Pick push opens the loop's pick sheet; the tap names it from the loop's group.
        let loopTaps = PushAppDelegate()
        var pickPush = PushPayload.from(["shepherd": ["hostID": hostID.uuidString, "agentID": automationID,
            "eventID": eventID.uuidString, "kind": "needsAnswer"]])!
        await loopTaps.act(UNNotificationDefaultActionIdentifier, text: nil, payload: pickPush, thread: "automation:\(automationID)")
        assert(loopTaps.pendingPayloads.last?.destination == .loopPick(automationID), "a loop's pick push opens its pick")
        await loopTaps.act(UNNotificationDefaultActionIdentifier, text: nil, payload: automationPush, thread: "automation:\(automationID)")
        assert(loopTaps.pendingPayloads.last?.destination == .automation(automationID), "any other loop push opens the loop")
        pickPush.destination = .loopPick(automationID)
        assert(PushRouter.route(pickPush) == .automations(.pick(host: hostID, automation: AutomationID(rawValue: automationID))))
        assert(PushButtons.actions(kind: "needsAnswer", options: []) == nil)
        let options = ["order_id", "payment_id"]
        assert(PushButtons.optionIndex("option:1", of: options) == 1)
        assert(PushButtons.optionIndex("option:2", of: options) == nil && PushButtons.optionIndex("open", of: options) == nil)
        let categories = Dictionary(uniqueKeysWithValues: PushButtons.categories.map { ($0.identifier, $0.actions.map(\.identifier)) })
        assert(categories == ["needsAnswer": ["reply", "open"], "error": ["open"], "done": ["review"]])

        let suite = FileManager.default.temporaryDirectory.appendingPathComponent("push-check-\(UUID())").path
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        try await answers(defaults: defaults)
        let memory = PushKeychainMemory()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RelayStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MobileHost(record: RemoteHostRecord(id: hostID, name: "Fixture", address: "localhost", port: 1))
        let fresh = PushManager(defaults: defaults, keychain: .memory(memory), session: session,
                                authorize: { fatalError("permission requested") }, registerToken: {})
        assert(!fresh.isEnabled(host: hostID))
        defaults.set([hostID.uuidString], forKey: "shepherd.ios.push.enabledHosts")
        let manager = PushManager(defaults: defaults, keychain: .memory(memory), session: session,
                                  authorize: { fatalError("permission requested") }, registerToken: {})
        let credential = PushKeychain.Credential(registrationID: UUID().uuidString.lowercased(),
            sendToken: String(repeating: "ab", count: 32), manageToken: String(repeating: "cd", count: 32), deviceTokenHex: "1122")
        memory.save(credential, host: hostID)
        RelayStub.set([(204, "")])
        await manager.renewOnForeground(hosts: [host])
        await manager.renewOnForeground(hosts: [host])
        assert(RelayStub.methods == ["PATCH"])
        assert(memory.read(host: hostID) == credential)

        manager.resetSession()
        RelayStub.set([(204, "")])
        async let first: Void = manager.renew(host: host)
        async let second: Void = manager.renew(host: host)
        _ = await (first, second)
        assert(RelayStub.methods == ["PATCH"], "concurrent renewals must serialize")
        manager.setDeviceToken(Data([0x33, 0x44]))
        RelayStub.set([(204, "")])
        await manager.renew(host: host)
        assert(memory.read(host: hostID)?.deviceTokenHex == "3344")
        manager.setDeviceToken(Data([0x55, 0x66]))
        RelayStub.set([(500, "")])
        await manager.renew(host: host)
        assert(manager.hostStates[hostID]?.error != nil)
        RelayStub.set([(204, "")])
        await manager.renew(host: host)
        assert(RelayStub.methods == ["PATCH"] && manager.hostStates[hostID]?.error == nil,
               "a persisted rotated token must not suppress retry after a failed PATCH")

        manager.resetSession()
        let replacement = credential.registrationID
        RelayStub.set([(401, ""), (201, "{\"id\":\"\(replacement)\",\"sendToken\":\"\(credential.sendToken)\",\"manageToken\":\"\(credential.manageToken)\"}")])
        await manager.renewOnForeground(hosts: [host])
        assert(RelayStub.methods == ["PATCH", "POST"])
        assert(memory.read(host: hostID)?.registrationID == replacement)

        RelayStub.set([(401, ""), (401, "")])
        await manager.disable(hostID: hostID)
        assert(manager.isEnabled(host: hostID) && manager.hostStates[hostID]?.revokeFailed == true)
        do { try await manager.forget(host: hostID) {}; assertionFailure("forget must fail") } catch {}
        assert(manager.isEnabled(host: hostID) && memory.read(host: hostID) != nil)

        // Settings ▸ General outlives the app, and a phone that never chose sends everything.
        assert(manager.preferences == RemotePushPreferences())
        let chosen = RemotePushPreferences(topics: [.questions], awayOnly: false)
        await manager.setPreferences(chosen, hosts: [])
        assert(PushManager(defaults: defaults, keychain: .memory(memory), session: session, registerToken: {}).preferences == chosen)
        let restored = PushManager(defaults: defaults, keychain: .memory(memory), session: session, registerToken: {})
        RelayStub.set([])
        await manager.renew(host: host)
        await restored.renew(host: host)
        assert(RelayStub.methods.isEmpty && restored.hostStates[hostID]?.revokeFailed == true)

        let timeout = PushManager(defaults: defaults, keychain: .memory(), tokenTimeout: .milliseconds(1), registerToken: {})
        do { _ = try await timeout.obtainDeviceToken(); assertionFailure("token wait must time out") } catch {}
        timeout.setDeviceToken(Data([0x11]))
        let recoveredToken = try await timeout.obtainDeviceToken()
        assert(recoveredToken == "11")

        var enabled: Set<UUID> = [hostID]
        manager.onEnabledHostsChanged = { enabled = $0 }
        RelayStub.set([(200, "")])
        await manager.disable(hostID: hostID)
        assert(manager.isEnabled(host: hostID), "DELETE must confirm 204")
        RelayStub.set([(204, "")])
        await manager.disable(hostID: hostID)
        assert(!manager.isEnabled(host: hostID) && enabled.isEmpty && memory.read(host: hostID) == nil)

        try await manager.forget(host: hostID) {}
        await manager.enable(host: host)
        assert(manager.hostStates[hostID] == nil, "a stale window must not re-enable a forgotten host")

        memory.save(credential, host: hostID)
        var locked = PushKeychainAccess.memory(memory)
        locked.remove = { _ in throw PushError.keychainFailure("locked") }
        let failed = PushManager(defaults: defaults, keychain: locked, session: session, registerToken: {})
        RelayStub.set([(204, "")])
        await failed.disable(hostID: hostID)
        assert(failed.hostStates[hostID]?.error != nil && memory.read(host: hostID) == credential)

        // A followed thread on a Mac that dropped is left as last sent, not re-stamped as running.
        let followedAgent = Agent(id: AgentID(rawValue: agentID.uuidString.lowercased()), name: "followed", spaceID: SpaceID(),
                                  tabID: TabID(), status: .working)
        let followedRef = AgentRef(host: hostID, agent: followedAgent.id)
        func fleet(_ phase: RemoteHostPhase) -> FleetModel {
            FleetModel(hosts: [FleetHost(id: hostID, name: "Studio", address: "studio.local", port: 7433, phase: phase,
                                         state: ShepherdState(agents: [followedAgent]))], digests: [:])
        }
        assert(GlanceBridge.offline(GlanceBridge.id(followedRef), in: fleet(.disconnected)))
        assert(!GlanceBridge.offline(GlanceBridge.id(followedRef), in: fleet(.connected)))

        // A thread on screen takes its pushes down; a Mac saying a thread no longer waits takes that question's.
        func sent(_ agent: String, _ kind: String) -> PushPayload {
            PushPayload.from(["shepherd": ["hostID": hostID.uuidString, "agentID": agent, "eventID": UUID().uuidString, "kind": kind]])!
        }
        let asker = agentID.uuidString.lowercased()
        let shown = [DeliveredPushes.Delivered(id: "asked", payload: sent(asker, "needsAnswer")),
                     DeliveredPushes.Delivered(id: "done", payload: sent(asker, "done")),
                     DeliveredPushes.Delivered(id: "pick", payload: sent(automationID, "needsAnswer"))]
        var removed: [String] = []
        let taken = DeliveredPushes(delivered: { shown }, remove: { removed += $0 })
        func thread(_ status: AgentStatus) -> [Agent] {
            [Agent(id: AgentID(rawValue: asker), name: "asker", spaceID: SpaceID(), tabID: TabID(), status: status)]
        }
        await taken.heard(host: hostID, agents: thread(.blocked), newConnection: true)
        assert(removed.isEmpty, "a waiting thread keeps its push")
        await taken.heard(host: hostID, agents: thread(.working), newConnection: false)
        assert(removed == ["asked"], "an answered question goes; a finished push and a loop's pick stay")
        removed = []
        await taken.heard(host: hostID, agents: thread(.working), newConnection: false)
        assert(removed.isEmpty, "nothing stopped waiting")
        await taken.heard(host: hostID, agents: thread(.idle), newConnection: true)
        assert(removed == ["asked"], "answered while the app was away")
        removed = []
        await taken.read(AgentRef(host: hostID, agent: AgentID(rawValue: asker)))
        assert(removed == ["asked", "done"])

        // A push that lands while its thread is on screen goes when the thread leaves.
        var landed: [DeliveredPushes.Delivered] = []
        removed = []
        let watched = DeliveredPushes(delivered: { landed }, remove: { removed += $0 })
        await DeliveredPushes.read(AgentRef(host: hostID, agent: AgentID(rawValue: asker)), in: watched) {
            landed = [DeliveredPushes.Delivered(id: "late", payload: sent(asker, "done"))]
        }
        assert(removed.contains("late"), "read again as the thread leaves the screen")

        // Early tap survives delegate configuration without a window, then drains once.
        defaults.set(RemoteHostRecord.encodeList([host.record]), forKey: MobileHosts.recordsKey)
        let hosts = MobileHosts(defaults: defaults, tokens: .memory())
        let router = PushRouter(), windows = MobileWindows(), delegate = PushAppDelegate()
        delegate.receive(payload)
        delegate.configure(push: manager, router: router, hosts: hosts, windows: windows)
        assert(router.pending == payload)
        let navigator = MobileNavigator()
        let firstWindow = MobileWindowSeed(), secondWindow = MobileWindowSeed()
        let secondNavigator = MobileNavigator()
        windows.register(firstWindow, navigator: navigator)
        windows.register(secondWindow, navigator: secondNavigator)
        router.drainPending(hosts: hosts, windows: windows)
        assert(router.pending == payload, "registration alone is not a ready foreground scene")
        windows.setPhase(firstWindow.id, .background, hosts: hosts)
        windows.setPhase(secondWindow.id, .active, hosts: hosts)
        router.drainPending(hosts: hosts, windows: windows)
        assert(router.pending == nil && secondNavigator.selectedThread == payload.agentRef)
        assert(navigator.selectedThread == nil)
        assert(PushAppDelegate.foregroundPresentation == [.banner, .list, .sound],
               "foreground pushes still present while their matching thread is visible")
        windows.setPhase(firstWindow.id, .active, hosts: hosts)
        navigator.open(.settings(.root))
        delegate.receive(payload)
        assert(router.pending == nil && navigator.selectedThread == payload.agentRef)
        windows.setPhase(firstWindow.id, .inactive, hosts: hosts)
        navigator.open(.settings(.root))
        delegate.receive(payload)
        assert(navigator.selectedThread == nil, "active beats most recently active")
        windows.setPhase(secondWindow.id, .inactive, hosts: hosts)
        delegate.receive(payload)
        assert(navigator.selectedThread == payload.agentRef, "most recent wins among inactive scenes")
        hosts.setForeground(false)

        host.enablePushFixture()
        let intentMemory = PushKeychainMemory()
        var failingSave = PushKeychainAccess.memory(intentMemory)
        failingSave.save = { _, _ in throw PushError.keychainFailure("locked") }
        let noSave = PushManager(defaults: defaults, keychain: failingSave, session: session,
                                 authorize: { true }, registerToken: {})
        noSave.setDeviceToken(Data([0x55]))
        RelayStub.set([])
        await noSave.enable(host: host)
        assert(RelayStub.methods.isEmpty && intentMemory.read(host: hostID) == nil)

        let retry = PushManager(defaults: defaults, keychain: .memory(intentMemory), session: session,
                                authorize: { true }, registerToken: {})
        retry.setDeviceToken(Data([0x55]))
        RelayStub.set([(0, "")]) // the relay may have committed before the connection dropped
        await retry.enable(host: host)
        let intent = intentMemory.read(host: hostID)!
        assert(intent.sendToken.count == 64 && intent.manageToken.count == 64 && intent.sendToken != intent.manageToken)
        assert(RelayStub.methods == ["POST"])
        retry.setDeviceToken(Data([0x66]))
        RelayStub.set([(401, ""), (201, "echo")])
        await retry.enable(host: host)
        let retained = intentMemory.read(host: hostID)!
        assert(retained.registrationID == intent.registrationID && retained.sendToken == intent.sendToken)
        assert(retained.manageToken == intent.manageToken && retained.deviceTokenHex == "66")
        assert(retry.isEnabled(host: hostID) && retry.hostStates[hostID]?.error == nil)

        var hostTokens = HostTokens.memory()
        hostTokens.remove = { _ in throw PushError.keychainFailure("host token locked") }
        let retryableHosts = MobileHosts(defaults: defaults, tokens: hostTokens)
        RelayStub.set([(204, "")])
        do {
            try await retry.forget(host: hostID) { try retryableHosts.forget(hostID) }
            assertionFailure("host removal must fail")
        } catch {}
        assert(retryableHosts.host(hostID) != nil)
        assert(!retry.isEnabled(host: hostID) && retry.hostStates[hostID]?.revokeFailed == false,
               "successful revocation stays confirmed even if host removal fails")
        RelayStub.set([(201, "echo")])
        await retry.enable(host: host)
        assert(retry.isEnabled(host: hostID) && retry.hostStates[hostID]?.error == nil,
               "failed host removal must not tombstone a retryable host")
        RelayStub.set([(204, "")])
        try await retry.forget(host: hostID) {}
        RelayStub.set([])
        await retry.enable(host: host)
        assert(RelayStub.methods.isEmpty && retry.hostStates[hostID] == nil)

        // Replies must match the pre-owned identity and use full-length credentials.
        for send in ["ab", String(repeating: "ef", count: 32)] {
            RelayStub.set([(201, "{\"id\":\"\(intent.registrationID)\",\"sendToken\":\"\(send)\",\"manageToken\":\"\(intent.manageToken)\"}")])
            do {
                _ = try await PushRelay.register(deviceToken: "55", environment: PushEnvironment.current,
                                                 hostID: hostID, credential: intent, session: session)
                assertionFailure("invalid or mismatched credential must be rejected")
            } catch {}
        }

        let alerts = GoalNotifications(bundleID: "com.bailycase.shepherd.ios")
        let granted = try await alerts.authorizeLocalAlert(host: hostID) { true }
        assert(granted, "local goal alerts must work on iPad as well as iPhone")
        let allowed = try await alerts.authorizeLocalAlert(host: hostID) {
            await Task.yield()
            alerts.pushEnabledHosts.insert(hostID)
            return true
        }
        assert(!allowed, "push enabled during permission must suppress the local post")
        print("PUSH CHECK COMPLETE: payload, renewal, durable intent, failed revoke/forget, multiwindow taps, local goal availability, permission race")
    }
}

extension PushTests {
    /// Reply… goes over the first of the Mac's routes that answers, to the question the push asked or to none.
    @MainActor static func answers(defaults: UserDefaults) async throws {
        let fleet = FakeFleet(), hostID = UUID()
        let mac = try FakeMac(name: "Mac mini", fleet: fleet)
        defer { mac.stop() }
        let record = RemoteHostRecord(id: hostID, name: "Mac mini", routes: [
            RemoteHostRoute(host: "127.0.0.1", port: 1), RemoteHostRoute(host: "127.0.0.1", port: mac.port),
        ])
        defaults.set(RemoteHostRecord.encodeList([record]), forKey: MobileHosts.recordsKey)
        let tokens = HostTokens.memory()
        try tokens.save(fleet.pastedToken, hostID)
        let hosts = MobileHosts(defaults: defaults, tokens: tokens)
        defer { defaults.removeObject(forKey: MobileHosts.recordsKey) }

        func push(_ detail: [String: Any]? = nil, dialog: String? = nil, alert: String) -> PushPayload {
            let event = dialog.map { NotificationAnswer.eventID(generation: "g1", dialog: $0) } ?? UUID()
            var shepherd: [String: Any] = ["hostID": hostID.uuidString, "agentID": UUID().uuidString,
                                           "eventID": event.uuidString, "kind": "needsAnswer"]
            shepherd["detail"] = detail
            var payload = PushPayload.from(["shepherd": shepherd])!
            payload.alert = alert
            return payload
        }
        func reply(_ text: String, to payload: PushPayload) async -> String? {
            do {
                try await PushActions.answer(.words(text), payload: payload, hosts: hosts)
                return nil
            } catch { return (error as? GlanceFailure)?.message ?? "\(error)" }
        }
        fleet.dialogs = [NativeThreadDialog(id: "d1", kind: .input, title: "Which key?"),
                         NativeThreadDialog(id: "d2", kind: .input, title: "Which branch?")]
        let second = push(dialog: "d2", alert: "Which branch?")
        var failure = await reply("main", to: second)
        assert(failure == nil && fleet.answers == ["d2": .input(value: "main")], "the second route answers the question asked: \(failure ?? "")")
        failure = await reply("order_id", to: push(alert: "Which key?"))
        assert(failure == nil && fleet.answers["d1"] == .input(value: "order_id"), "an older host's push is matched by its words")
        fleet.dialogs = [NativeThreadDialog(id: "d3", kind: .input, title: "Which branch?")]
        failure = await reply("main", to: second)
        assert(failure == "That question was already answered." && fleet.answers["d3"] == nil, "the same words, another question")
        failure = await reply("order_id", to: push(["options": 7], alert: "Which key?"))
        assert(failure == NotificationAnswer.Refusal.unsure.message && fleet.answers["d3"] == nil)
        // The app's own handling of a button: the second of two options that read the same.
        let taps = PushAppDelegate()
        taps.mobileHosts = hosts
        fleet.dialogs = [NativeThreadDialog(id: "d4", kind: .select, title: "Deploy?", options: ["Deploy\nto staging", "Deploy\nto production"])]
        await taps.act("option:1", text: nil, payload: push(["options": ["Deploy", "Deploy"]], dialog: "d4", alert: "Deploy?"), thread: "thread:x")
        assert(fleet.answers["d4"] == .select(value: "Deploy\nto production"), "an option button answers by its number")
        // A hook's consent is given in its thread: not from a push, nor from a widget or Live Activity drawn before that was so.
        fleet.dialogs = [NativeThreadDialog(id: "d5", kind: .select, title: NativeHookAsk.title, options: [NativeHookAsk.deny, NativeHookAsk.allow]),
                         NativeThreadDialog(id: "d6", kind: .select, title: "Which key?", options: ["order_id", "payment_id"])]
        func glance(_ option: String, dialog: String) async -> String? {
            do {
                try await GlanceBridge.answer(.select(value: option), dialogID: dialog, session: SHGlance.Session(piSessionID: "s1", generation: "g1"),
                                              host: hostID.uuidString, agent: UUID().uuidString, hosts: hosts)
                return nil
            } catch { return (error as? GlanceFailure)?.message ?? "\(error)" }
        }
        let refused = NotificationAnswer.Refusal.unanswerable.message
        let byPush = await reply(NativeHookAsk.allow, to: push(dialog: "d5", alert: "A hook")), byGlance = await glance(NativeHookAsk.allow, dialog: "d5")
        assert(byPush == refused && byGlance == refused && fleet.answers["d5"] == nil, "a hook is never approved outside its thread")
        let unseen = await glance(NativeHookAsk.allow, dialog: "d7")
        assert(unseen == refused && fleet.answers["d7"] == nil, "a question the host left out of the snapshot is not answered unseen")
        let beside = await glance("payment_id", dialog: "d6")
        assert(beside == nil && fleet.answers["d6"] == .select(value: "payment_id"), "the question beside it still takes its answer: \(beside ?? "")")
        let kept = PushActions.failure(failure!, text: " order_id ", thread: "thread:x")
        assert(kept.body == "\(failure!)\nYour answer: order_id" && kept.threadIdentifier == "thread:x")
        print("PASS: push answers")
    }
}

private final class RelayStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var replies: [(Int, String)] = []
    private static var requests: [String] = []
    static var methods: [String] { lock.withLock { requests } }
    static func set(_ values: [(Int, String)]) { lock.withLock { replies = values; requests = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.requests.append(request.httpMethod!)
            precondition(!Self.replies.isEmpty, "Unexpected relay request")
            return Self.replies.removeFirst()
        }
        if reply.0 == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        var body = reply.1
        if body == "echo" {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
            }
            let fields = try! JSONDecoder().decode([String: String].self, from: data)
            precondition(fields.count == 6 && fields["deviceToken"] != nil)
            body = String(data: try! JSONEncoder().encode(fields.filter { ["id", "sendToken", "manageToken"].contains($0.key) }), encoding: .utf8)!
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
