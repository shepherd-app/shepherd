import Foundation
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Antigravity limits", .integrationTimeLimit)
struct AntigravityLimitsTests {
    private static func answer(_ remaining: Double) -> String {
        #"{"quota":{"groups":[{"name":"Gemini models","buckets":[{"name":"Weekly Limit","window":"weekly","remaining_fraction":\#(remaining)}]}]}}"#
    }

    private func asked(_ stub: StubAgy) -> Int { stub.launches().filter { $0.argv == ["usage", "--json"] }.count }

    @Test func agyIsAskedOnceAMinuteAndAFailedAnswerKeepsTheLastOne() throws {
        let root = try makeScratchDirectory("agy-limits")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(in: root.appendingPathComponent("stub"), acp: ["usage": Self.answer(0.4)])
        let home = root.appendingPathComponent("home")
        let usage = AntigravityUsage(home: home, timeout: 5)
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
        let now = Date().timeIntervalSince1970
        func refresh(_ after: Double) -> Bool { usage.refresh(binary: stub.executable, environment: environment, now: now + after) }

        #expect(refresh(0))
        #expect(usage.known()?.windows.map(\.name) == ["Week"] && usage.known()?.observedAt == now)
        #expect(!refresh(59) && asked(stub) == 1)
        #expect(!refresh(61) && asked(stub) == 2, "the same numbers are no change")

        // An error, noise, and an agy without the command.
        for (index, orders) in [["usage": Self.answer(0.1), "usageStatus": "1"], ["usage": "quota info unavailable"], [:]].enumerated() {
            try stub.script(acp: orders)
            #expect(!refresh(122 + Double(index) * 61))
            #expect(usage.known()?.windows.first?.usedPercent == 60)
        }
        #expect(asked(stub) == 5)
        // A relaunch keeps to the minute by what was saved.
        let relaunched = AntigravityUsage(home: home)
        #expect(relaunched.known() == usage.known())
        #expect(!relaunched.refresh(binary: stub.executable, environment: environment, now: now + 62))
        #expect(asked(stub) == 5)

        try stub.script(acp: ["usage": Self.answer(0.1)])
        #expect(refresh(400) && usage.known()?.windows.first?.usedPercent == 90)
        let launch = try #require(stub.launches().last)
        #expect(launch.cwd.hasSuffix("/home"))
    }

    @Test func anAnswerThatNeverComesOrIsTooLongIsNothing() throws {
        let root = try makeScratchDirectory("agy-limits-bounds")
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? ""]
        let hung = try StubAgy(in: root.appendingPathComponent("hung"), acp: ["usageHangs": "yes"])
        let slow = AntigravityUsage(home: root.appendingPathComponent("a"), timeout: 1)
        #expect(!slow.refresh(binary: hung.executable, environment: environment))
        let loud = try StubAgy(in: root.appendingPathComponent("loud"),
                               acp: ["usage": Self.answer(0.4) + String(repeating: " ", count: 2 << 20)])
        let bounded = AntigravityUsage(home: root.appendingPathComponent("b"), timeout: 5)
        #expect(!bounded.refresh(binary: loud.executable, environment: environment))
        #expect(slow.known() == nil && bounded.known() == nil)
    }

    @Test func theRowCarriesTheLastLimitsUntilSignOut() throws {
        let root = try makeScratchDirectory("agy-limits-row")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(installedIn: root, acp: ["usage": Self.answer(0.4)])
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root),
                                             loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in })
        let account = AntigravityAccount(discovery: discovery, catalog: AntigravityModelCache(),
                                         usage: AntigravityUsage(home: root.appendingPathComponent("home"), timeout: 5))
        #expect(account.read(force: false).usage == nil, "reading the row asks for no limits")
        #expect(asked(stub) == 0)
        #expect(account.refreshUsage())
        #expect(account.read(force: false).usage?.map(\.usedPercent) == [60])
        #expect(account.read(force: false).usageObservedAt != nil)

        try stub.script(signedIn: false)
        #expect(account.read(force: false).usage == nil)
        try stub.script(signedIn: true)
        #expect(account.read(force: false).usage == nil, "another account's limits are gone for good")
    }
}
