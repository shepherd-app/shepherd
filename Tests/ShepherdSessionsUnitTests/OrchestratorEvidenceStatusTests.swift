import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct OrchestratorEvidenceStatusTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let prHeadSHA = String(repeating: "a", count: 40)
    let mergeCommitSHA = String(repeating: "b", count: 40)
    let releaseNewSHA = String(repeating: "c", count: 40)
    let releaseOldSHA = String(repeating: "d", count: 40)
    let shepherdRepo = OrchestratorEvidenceDelivery.shepherdRepoKey

    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _commands: [ForgeCommand] = []
        var commands: [ForgeCommand] { lock.withLock { _commands } }
        func record(_ command: ForgeCommand) { lock.withLock { _commands.append(command) } }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ date: Date) { current = date }
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    private final class ContinuationLatch<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<T, Never>?
        private var pendingValue: T?

        func wait() async -> T {
            await withCheckedContinuation { continuation in
                let immediate: T? = lock.withLock {
                    if let pendingValue {
                        self.pendingValue = nil
                        return pendingValue
                    }
                    waiting = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        }

        func release(_ value: T) {
            let cont: CheckedContinuation<T, Never>? = lock.withLock {
                if let waiting {
                    self.waiting = nil
                    return waiting
                }
                pendingValue = value
                return nil
            }
            cont?.resume(returning: value)
        }
    }

    private func makeSpace(repoKey: String?) -> Space {
        var space = Space(name: "Project", path: "/tmp/project")
        space.repoKey = repoKey
        return space
    }

    private func makeMergedWork(
        space: Space,
        prNumber: Int = 100,
        baseRefName: String? = "nightly",
        repoKey: String? = nil
    ) throws -> (OrchestratorLead, OrchestratorWork) {
        var lead = OrchestratorLead()
        let thread = AgentID()
        let id = try lead.add(.init(title: "Ship fix", brief: "Fix", spaceID: space.id), at: now)
        let repo = (repoKey ?? space.repoKey).map { OrchestratorRepository(key: $0, path: "/tmp/repo") }
        _ = lead.claim(id, thread: thread, branch: "fix/ship", repository: repo, at: now)
        _ = lead.started(id, thread: thread, model: nil)
        lead.commitVerified(thread, commit: prHeadSHA)
        lead.turnEnded(thread, text: "Merged", pullRequest: .init(
            number: prNumber,
            url: "https://github.com/shepherd-app/shepherd/pull/\(prNumber)",
            merged: true,
            head: prHeadSHA,
            checks: .passed,
            availability: .closed,
            baseRefName: baseRefName
        ), at: now)
        return (lead, try #require(lead[id]))
    }

    private func graphQLJSON(
        prNumber: Int = 100,
        baseRefName: String? = "nightly",
        mergeCommit: String? = nil,
        hasNextPage: Bool = false,
        releases: [(tag: String, draft: Bool, commit: String, assets: [String], annotated: Bool)]
    ) -> String {
        let mergeJSON = mergeCommit.map { "{\"oid\":\"\($0)\"}" } ?? "null"
        let baseJSON = baseRefName.map { "\"\($0)\"" } ?? "null"
        let releaseNodes = releases.map { r in
            let target = r.annotated
                ? "{\"__typename\":\"Tag\",\"target\":{\"oid\":\"\(r.commit)\"}}"
                : "{\"__typename\":\"Commit\",\"oid\":\"\(r.commit)\"}"
            let assets = r.assets.map { "{\"name\":\"\($0)\"}" }.joined(separator: ",")
            return """
            {"tagName":"\(r.tag)","isDraft":\(r.draft ? "true" : "false"),"tag":{"target":\(target)},"releaseAssets":{"nodes":[\(assets)]}}
            """
        }.joined(separator: ",")
        return """
        {"data":{"repository":{"nameWithOwner":"shepherd-app/shepherd","pullRequest":{"number":\(prNumber),"state":"MERGED","baseRefName":\(baseJSON),"mergeCommit":\(mergeJSON)},"releases":{"pageInfo":{"hasNextPage":\(hasNextPage ? "true" : "false")},"nodes":[\(releaseNodes)]}}}}
        """
    }

    // MARK: - Tag parsing & repo key resolution

    @Test func parseTagMatchesReleaseRulesAndRejectsRCAndInvalidTags() {
        let nightly = OrchestratorPublicationLookup.parseTag("nightly-202701012249")
        #expect(nightly?.channel == .nightly)
        #expect(nightly?.version == "0.0.0-nightly.202701012249")
        #expect(nightly?.expectedAsset == "Shepherd-Nightly.dmg")

        let stable = OrchestratorPublicationLookup.parseTag("v1.4.2")
        #expect(stable?.channel == .stable)
        #expect(stable?.version == "1.4.2")
        #expect(stable?.expectedAsset == "Shepherd.dmg")

        let beta = OrchestratorPublicationLookup.parseTag("v1.4.2-beta.3")
        #expect(beta?.channel == .beta)
        #expect(beta?.version == "1.4.2-beta.3")
        #expect(beta?.expectedAsset == "Shepherd.dmg")

        #expect(OrchestratorPublicationLookup.parseTag("v1.4.2-rc.1") == nil)
        #expect(OrchestratorPublicationLookup.parseTag("nightly-123") == nil)
        #expect(OrchestratorPublicationLookup.parseTag("random-tag") == nil)
    }

    @Test func projectRepoKeyResolvesFromTrustedSourcesInPriorityOrder() throws {
        let space = makeSpace(repoKey: "github.com/acme/from-space")
        var lead = OrchestratorLead()
        let thread = AgentID()
        let id = try lead.add(.init(title: "Work", brief: "Do", spaceID: space.id), at: now)
        _ = lead.claim(id, thread: thread, branch: "feat/a",
                       repository: .init(key: "github.com/acme/from-repo", path: "/tmp/repo"), at: now)
        let item = try #require(lead[id])
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: item, spaces: [space]) == "github.com/acme/from-repo")

        let id2 = try lead.add(.init(title: "Work 2", brief: "Do", spaceID: space.id), at: now)
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: try #require(lead[id2]), spaces: [space]) == "github.com/acme/from-space")

        let bareSpace = makeSpace(repoKey: nil)
        let id3 = try lead.add(.init(title: "Work 3", brief: "Do", spaceID: bareSpace.id), at: now)
        let t3 = AgentID()
        _ = lead.claim(id3, thread: t3, branch: "feat/c", at: now)
        _ = lead.started(id3, thread: t3, model: nil)
        lead.turnEnded(t3, text: "PR", pullRequest: .init(
            number: 9, url: "https://github.com/shepherd-app/shepherd/pull/9",
            merged: false, head: prHeadSHA, checks: .passed, availability: .open, baseRefName: "nightly"), at: now)
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: try #require(lead[id3]), spaces: [bareSpace]) == shepherdRepo)
    }

    // MARK: - Real production assembly with fake ForgeService.Runner responses

    @Test func productionAssemblyPositivePublicationAndInstalledUsesMergeCommitNotPRHead() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1647)
        let log = CallLog()
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1647,
            baseRefName: "nightly",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020200", draft: true, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
                (tag: "v1.0.0-rc.1", draft: false, commit: releaseNewSHA, assets: ["Shepherd.dmg"], annotated: false),
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: true),
            ]
        )
        let runner: ForgeService.Runner = { command in
            log.record(command)
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(errors: "unexpected command", status: 1)
        }

        let update = HostUpdateStatus(
            version: "0.0.0-nightly.202701020100", build: "1650", channel: "nightly",
            phase: .upToDate, canInstall: false
        )
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: update, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: runner, lookup: lookup
        )

        #expect(ev.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(ev.availability == .available(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650"))
        #expect(ev.installed == .verified(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))
        #expect(log.commands.contains { $0.arguments.contains("repos/shepherd-app/shepherd/compare/\(mergeCommitSHA)...\(releaseNewSHA)") })
        #expect(!log.commands.contains { $0.arguments.joined(separator: " ").contains(prHeadSHA) })
    }

    @Test func productionAssemblyOlderInstalledHostReportsNotInstalled() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1648)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1648,
            baseRefName: "nightly",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
                (tag: "nightly-202701011800", draft: false, commit: releaseOldSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","ahead_by":0,"behind_by":4}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"identical","ahead_by":0,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        let update = HostUpdateStatus(
            version: "0.0.0-nightly.202701011800", build: "1643", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.202701020100", canInstall: true
        )
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: update, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )

        #expect(ev.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(ev.availability == .available(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil))
        #expect(ev.installed == .notInstalled(
            host: .init(channel: .nightly, version: "0.0.0-nightly.202701011800", build: "1643"),
            expectedVersion: "0.0.0-nightly.202701020100", expectedBuild: nil
        ))
    }

    @Test func productionAssemblyNewerHostWithoutProofStaysUnknown() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1649)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1649,
            baseRefName: "nightly",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        let update = HostUpdateStatus(
            version: "0.0.0-nightly.202701020500", build: "1660", channel: "nightly",
            phase: .upToDate, canInstall: false
        )
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: update, edition: .nightly,
            runningBuild: "1660", runningVersion: "0.0.0-nightly.202701020500", diskBuild: "1660",
            runner: runner, lookup: lookup
        )

        #expect(ev.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(ev.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020500", build: "1660")))
        #expect(ev.availability == .unknown)
    }

    @Test func productionAssemblyDetectsRollbackAndDifferentDevice() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1650)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1650,
            baseRefName: "nightly",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        let evRollback = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(evRollback.installed == .rolledBack(
            host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1643"),
            previousBuild: "1650"
        ))

        let evOther = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            device: .otherDevice(name: "Mac Studio"),
            runner: runner, lookup: lookup
        )
        #expect(evOther.installed == .differentDevice(
            device: "Mac Studio",
            host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")
        ))
    }

    @Test func productionAssemblyUnrelatedProjectMakesZeroGitHubCalls() async throws {
        let unrelatedSpace = makeSpace(repoKey: "github.com/acme/web")
        let (lead, item) = try makeMergedWork(space: unrelatedSpace, prNumber: 42, baseRefName: "main", repoKey: "github.com/acme/web")
        let log = CallLog()
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let runner: ForgeService.Runner = { command in
            log.record(command)
            return ForgeOutput(status: 1)
        }
        let update = HostUpdateStatus(version: "0.0.0-nightly.202701020100", build: "1650", channel: "nightly", phase: .upToDate)
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [unrelatedSpace], hostUpdate: update, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: runner, lookup: lookup
        )

        #expect(log.commands.isEmpty)
        #expect(ev.publication == .notApplicable(.unrelatedProject))
        #expect(ev.availability == .notApplicable(.unrelatedProject))
        #expect(ev.installed == .notApplicable(.unrelatedProject))
    }

    @Test func productionAssemblyCachesFreshSnapshotsAndRefreshesStaleEntries() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1651)
        let clock = MutableClock(now)
        let log = CallLog()
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2), clock: { clock.now })

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.withLock { value } }
            func set(_ next: Bool) { lock.withLock { value = next } }
        }
        let publishNew = Flag()
        let runner: ForgeService.Runner = { command in
            log.record(command)
            if command.arguments.contains("graphql") {
                let isPublished = publishNew.isSet
                let releases: [(String, Bool, String, [String], Bool)] = isPublished
                    ? [("nightly-202701020100", false, self.releaseNewSHA, ["Shepherd-Nightly.dmg"], false)]
                    : [("nightly-202701011800", false, self.releaseOldSHA, ["Shepherd-Nightly.dmg"], false)]
                return .json(self.graphQLJSON(prNumber: 1651, mergeCommit: self.mergeCommitSHA, hasNextPage: false, releases: releases))
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","ahead_by":0,"behind_by":2}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        let ev1 = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(ev1.publication == .notPublished)
        let callsAfterFirst = log.commands.count
        #expect(callsAfterFirst == 2)

        clock.advance(by: 30)
        _ = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(log.commands.count == callsAfterFirst)

        publishNew.set(true)
        clock.advance(by: 31)
        let ev2 = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: runner, lookup: lookup
        )
        #expect(ev2.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(ev2.installed == .verified(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))
    }

    // MARK: - F1: Real caller deadlines with noncooperative continuations, no follow-on/cache pollution, bounded in-flight, skip irrelevant relay

    @Test func f1NoncooperativeRunnerHitsRealDeadlineWithNoFollowOnOrCachePollution() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1652)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .milliseconds(60), maxInFlight: 2)
        let latch = ContinuationLatch<ForgeOutput>()
        let log = CallLog()

        let noncooperativeRunner: ForgeService.Runner = { command in
            log.record(command)
            if command.arguments.contains("graphql") {
                return await latch.wait()
            }
            return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
        }

        let started = ContinuousClock.now
        let evTimedOut = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: noncooperativeRunner, lookup: lookup
        )
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .milliseconds(500), "real caller deadline must not wait for uncancellable continuation")
        #expect(evTimedOut.publication == .unknown)
        #expect(evTimedOut.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))

        // Release the stuck GraphQL continuation AFTER timeout: must issue ZERO follow-on compare calls and NOT pollute cache.
        let lateSnapshot = graphQLJSON(
            prNumber: 1652,
            mergeCommit: mergeCommitSHA,
            releases: [(tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false)]
        )
        latch.release(.json(lateSnapshot))
        try? await Task.sleep(for: .milliseconds(40))
        #expect(log.commands.count == 1, "must not issue follow-on compare after deadline expired")

        // Subsequent healthy call must fetch fresh (not poisoned) and succeed.
        let fastLog = CallLog()
        let fastRunner: ForgeService.Runner = { command in
            fastLog.record(command)
            if command.arguments.contains("graphql") { return .json(lateSnapshot) }
            return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
        }
        let evRecovered = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: fastRunner, lookup: lookup
        )
        #expect(fastLog.commands.count == 2, "late timed-out snapshot must not have polluted cache")
        #expect(evRecovered.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(evRecovered.installed == .verified(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))
    }

    @Test func f1BoundedInFlightCapsStuckLookupsAndRelaysAndSkipsIrrelevantWork() async throws {
        // 1. Cap stuck lookup in-flight slots
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1653)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .milliseconds(40), maxInFlight: 1)
        let latch = ContinuationLatch<ForgeOutput>()
        let calls = CallLog()
        let stuckRunner: ForgeService.Runner = { command in
            calls.record(command)
            return await latch.wait()
        }
        _ = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: stuckRunner, lookup: lookup
        )
        #expect(calls.commands.count == 1)
        // Second call while slot 1 is still stuck must return immediately without spawning another runner call.
        let started = ContinuousClock.now
        let evCapped = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: stuckRunner, lookup: lookup
        )
        #expect(ContinuousClock.now - started < .milliseconds(100))
        #expect(evCapped.publication == .unknown)
        #expect(calls.commands.count == 1, "in-flight cap must prevent unbounded outstanding work")
        latch.release(ForgeOutput(status: 1))

        // 2. Bounded noncooperative relay
        let relaySlot = OrchestratorEvidenceStatus.RelaySlot(maxInFlight: 1)
        let relayLatch = ContinuationLatch<HostUpdateStatus?>()
        let relayStarted = ContinuousClock.now
        let r1 = await OrchestratorEvidenceStatus.readBoundedRelay(timeout: .milliseconds(40), slot: relaySlot) {
            await relayLatch.wait()
        }
        #expect(ContinuousClock.now - relayStarted < .milliseconds(300))
        #expect(r1 == nil)
        let r2 = await OrchestratorEvidenceStatus.readBoundedRelay(timeout: .milliseconds(40), slot: relaySlot) {
            Issue.record("must not start second relay while slot is held")
            return nil
        }
        #expect(r2 == nil)
        relayLatch.release(nil)

        // 3. Skip irrelevant relay for unmerged / feature branch / unrelated / research work
        var unmergedLead = OrchestratorLead()
        let t1 = AgentID()
        let wUnmerged = try unmergedLead.add(.init(title: "Open", brief: "Do", spaceID: space.id), at: now)
        _ = unmergedLead.claim(wUnmerged, thread: t1, branch: "feat/x", at: now)
        _ = unmergedLead.started(wUnmerged, thread: t1, model: nil)
        unmergedLead.turnEnded(t1, text: "PR", pullRequest: .init(
            number: 5, url: "https://github.com/shepherd-app/shepherd/pull/5",
            merged: false, head: prHeadSHA, checks: .passed, availability: .open, baseRefName: "nightly"), at: now)
        #expect(!OrchestratorEvidenceStatus.needsDeliveryLookup(for: try #require(unmergedLead[wUnmerged]), spaces: [space]))

        let (_, featureItem) = try makeMergedWork(space: space, prNumber: 6, baseRefName: "feat/parent")
        #expect(!OrchestratorEvidenceStatus.needsDeliveryLookup(for: featureItem, spaces: [space]))
    }

    // MARK: - F2: Exact offered release eligibility and ancestry required before available

    @Test func f2AvailabilityRequiresExactOfferedReleaseEligibilityAndAncestry() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1654)

        // 1. Unknown publication cannot prove availability even when Sparkle offers an update.
        let updateOffer = HostUpdateStatus(
            version: "0.0.0-nightly.202701011800", build: "1643", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.202701020100", canInstall: true
        )
        let evUnknownPub = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: updateOffer, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: nil
        )
        #expect(evUnknownPub.publication == .unknown)
        #expect(evUnknownPub.availability == .unknown)

        // 2. Offered release is older and proven NOT to contain mergeCommit -> notAvailable.
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))
        let snapshot = graphQLJSON(
            prNumber: 1654,
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
                (tag: "nightly-202701011800", draft: false, commit: releaseOldSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","ahead_by":0,"behind_by":3}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }
        let olderOffer = HostUpdateStatus(
            version: "0.0.0-nightly.202701011200", build: "1640", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.202701011800", canInstall: true
        )
        let evOlderOffer = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: olderOffer, edition: .nightly,
            runningBuild: "1640", runningVersion: "0.0.0-nightly.202701011200", diskBuild: "1640",
            runner: runner, lookup: lookup
        )
        #expect(evOlderOffer.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(evOlderOffer.availability == .notAvailable(reason: "offered release does not contain change"))

        // 3. Unrelated/unproven offered version not in verified releases -> unknown.
        let unrelatedOffer = HostUpdateStatus(
            version: "0.0.0-nightly.202701011200", build: "1640", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.202701029999", canInstall: true
        )
        let evUnrelatedOffer = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: unrelatedOffer, edition: .nightly,
            runningBuild: "1640", runningVersion: "0.0.0-nightly.202701011200", diskBuild: "1640",
            runner: runner, lookup: lookup
        )
        #expect(evUnrelatedOffer.availability == .unknown)
    }

    // MARK: - F3: Appcast eligibility (`shepherd-appcast.json`), maintenance ordering/rollback, and missing coverage

    @Test func f3AppcastPolicyIneligibleExcludesReleaseEvenWithDMG() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1655)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1655,
            mergeCommit: mergeCommitSHA,
            hasNextPage: false,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA,
                 assets: ["Shepherd-Nightly.dmg", "shepherd-appcast.json"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/releases/tags/nightly-202701020100") {
                return .json(#"{"tag_name":"nightly-202701020100","draft":false,"assets":[{"id":777,"name":"shepherd-appcast.json"}]}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/releases/assets/777") {
                return .json(#"{"version":1,"tag":"nightly-202701020100","eligible":false}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        let update = HostUpdateStatus(
            version: "0.0.0-nightly.202701011800", build: "1643", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.202701020100", canInstall: true
        )
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: update, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        // DMG alone is insufficient when shepherd-appcast.json marks eligible: false.
        #expect(ev.publication == .unknown)
        #expect(ev.availability == .unknown)
    }

    @Test func f3MaintenanceOrderingRollbackAndMissingCoverageDoNotClaimNotPublished() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1656)

        // 1. Newer release by creation does NOT contain mergeCommit, earlier release DOES -> rolledBack (never notPublished).
        let lookupRollback = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))
        let rollbackSnapshot = graphQLJSON(
            prNumber: 1656,
            mergeCommit: mergeCommitSHA,
            hasNextPage: false,
            releases: [
                (tag: "nightly-202701020200", draft: false, commit: releaseOldSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let rollbackRunner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(rollbackSnapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","ahead_by":0,"behind_by":2}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }
        let evRollback = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: rollbackRunner, lookup: lookupRollback
        )
        #expect(evRollback.publication == .rolledBack(
            channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil,
            reason: "absent from newer nightly-202701020200"
        ))

        // 2. Truncated release list (hasNextPage == true) with no match -> unknown (never claim notPublished).
        let lookupTruncated = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))
        let truncatedSnapshot = graphQLJSON(
            prNumber: 1656,
            mergeCommit: mergeCommitSHA,
            hasNextPage: true,
            releases: [
                (tag: "nightly-202701020200", draft: false, commit: releaseOldSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let truncatedRunner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(truncatedSnapshot) }
            return .json(#"{"status":"behind","ahead_by":0,"behind_by":2}"#)
        }
        let evTruncated = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: truncatedRunner, lookup: lookupTruncated
        )
        #expect(evTruncated.publication == .unknown)
    }

    // MARK: - F4: nil stored base + fetched feature branch never match any channel

    @Test func f4NilStoredBaseWithFetchedFeatureBranchNeverMatchesAnyChannel() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1657, baseRefName: nil)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))
        let log = CallLog()

        let snapshot = graphQLJSON(
            prNumber: 1657,
            baseRefName: "feat/sub-branch",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: mergeCommitSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            log.record(command)
            if command.arguments.contains("graphql") { return .json(snapshot) }
            Issue.record("must not compare releases for a fetched feature branch")
            return ForgeOutput(status: 1)
        }
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: runner, lookup: lookup
        )
        #expect(log.commands.count == 1)
        #expect(ev.publication == .notApplicable(.nonReleaseBranch("feat/sub-branch")))
        #expect(ev.availability == .notApplicable(.nonReleaseBranch("feat/sub-branch")))
        #expect(ev.installed == .notApplicable(.nonReleaseBranch("feat/sub-branch")))
    }

    // MARK: - F5: Separate running host from GUI/disk/feed (handoff, tagged stable GUI closed, beta carrying stable)

    @Test func f5SeparatesRunningHostFromNewerGUIDuringHandoff() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1658)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1658,
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "nightly-202701020100", draft: false, commit: releaseNewSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
                (tag: "nightly-202701011800", draft: false, commit: releaseOldSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","ahead_by":0,"behind_by":3}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        // GUI is already on newer 202701020100 (#1650) during handoff, while actual running host is still on 202701011800 (#1643).
        let newerGUI = HostUpdateStatus(
            version: "0.0.0-nightly.202701020100", build: "1650", channel: "nightly",
            phase: .upToDate, canInstall: false
        )
        let ev = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: newerGUI, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1650",
            runner: runner, lookup: lookup
        )
        #expect(ev.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(ev.installed == .notInstalled(
            host: .init(channel: .nightly, version: "0.0.0-nightly.202701011800", build: "1643"),
            expectedVersion: "0.0.0-nightly.202701020100", expectedBuild: nil
        ))
        // GUI's upToDate for #1650 must not claim availability for mismatched running host #1643.
        #expect(ev.availability == .unknown)
    }

    @Test func f5TaggedStableWithGUIClosedAndBetaFeedCarryingStable() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1659, baseRefName: "master")
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .seconds(2))

        let snapshot = graphQLJSON(
            prNumber: 1659,
            baseRefName: "master",
            mergeCommit: mergeCommitSHA,
            releases: [
                (tag: "v1.4.2", draft: false, commit: releaseNewSHA, assets: ["Shepherd.dmg"], annotated: false),
            ]
        )
        let runner: ForgeService.Runner = { command in
            if command.arguments.contains("graphql") { return .json(snapshot) }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        // 1. Tagged stable binary with GUI closed (hostUpdate == nil)
        let evClosedGUI = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .main,
            runningBuild: "1650", runningVersion: "1.4.2", diskBuild: "1650",
            runner: runner, lookup: lookup
        )
        #expect(evClosedGUI.publication == .published(channel: .stable, version: "1.4.2", build: nil, tag: "v1.4.2"))
        #expect(evClosedGUI.availability == .unknown)
        #expect(evClosedGUI.installed == .verified(host: .init(channel: .stable, version: "1.4.2", build: "1650")))

        // 2. Beta feed carrying stable release v1.4.2 (beta is a superset of beta + stable)
        let betaOffer = HostUpdateStatus(
            version: "1.4.2-beta.1", build: "1648", channel: "beta",
            phase: .available, offeredVersion: "1.4.2", canInstall: true
        )
        let evBetaFeed = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: betaOffer, edition: .main,
            runningBuild: "1648", runningVersion: "1.4.2-beta.1", diskBuild: "1648",
            runner: runner, lookup: lookup
        )
        #expect(evBetaFeed.availability == .available(channel: .beta, version: "1.4.2", build: nil))
        #expect(evBetaFeed.installed == .unknown(host: .init(channel: .beta, version: "1.4.2-beta.1", build: "1648")))
    }

    // MARK: - F6: Missing behind_by or partial compare data cannot prove containment

    @Test func f6PartialCompareDataCannotProveContainment() {
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"ahead"}"#)) == .unknown)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"ahead","ahead_by":2}"#)) == .unknown)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"identical"}"#)) == .unknown)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"identical","ahead_by":1,"behind_by":0}"#)) == .unknown)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"ahead","ahead_by":0,"behind_by":0}"#)) == .unknown)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"ahead","ahead_by":1,"behind_by":0}"#)) == .contained)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"identical","ahead_by":0,"behind_by":0}"#)) == .contained)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"behind","ahead_by":0,"behind_by":2}"#)) == .notContained)
        #expect(OrchestratorPublicationLookup.parseCompare(.json(#"{"status":"diverged","ahead_by":1,"behind_by":1}"#)) == .notContained)
    }

    @Test func devBinaryWithoutBuildOrChannelKeepsInstalledUnknown() throws {
        let shepherdSpace = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: shepherdSpace, prNumber: 101)
        let delivery = OrchestratorEvidenceStatus.delivery(
            for: item, spaces: [shepherdSpace], hostUpdate: nil, edition: .main,
            runningBuild: nil, runningVersion: nil, diskBuild: nil
        )
        #expect(delivery.installed == nil)
        #expect(delivery.availability == nil)
        let ev = OrchestratorWorkEvidence.evaluate(item, in: lead, agents: [], delivery: delivery)
        #expect(ev.installed == .unknown(host: nil))
    }

    @Test func detailOutputExposesCompactEvidenceLine() throws {
        let shepherdSpace = makeSpace(repoKey: shepherdRepo)
        var lead = OrchestratorLead()
        let t1 = AgentID()
        let w1 = try lead.add(.init(title: "Evidence check", brief: "Do", spaceID: shepherdSpace.id), at: now)
        _ = lead.claim(w1, thread: t1, branch: "feat/ev",
                       repository: .init(key: shepherdRepo, path: "/tmp/shepherd"), at: now)
        _ = lead.started(w1, thread: t1, model: nil)
        lead.commitVerified(t1, commit: prHeadSHA)
        lead.turnEnded(t1, text: "Done", pullRequest: .init(
            number: 102, url: "https://github.com/shepherd-app/shepherd/pull/102",
            merged: false, head: prHeadSHA, checks: .passed, availability: .open, baseRefName: "nightly"), at: now)
        try lead.markReview(w1, head: prHeadSHA, action: .readyToMerge, evidence: "scripts/verify.py passed", proof: .github, at: now)

        let item = try #require(lead[w1])
        let detail = OrchestratorText.detail(item, in: lead, agents: [], lastMessage: nil)
        #expect(detail.contains("Evidence: tests verified (github @aaaaaaa) | review ready (@aaaaaaa, 0/2) | merge unmerged (PR #102) | publish not published | available not available (not merged) | installed not installed"))
    }
}
