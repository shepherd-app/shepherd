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

    private func makeSpace(repoKey: String?) -> Space {
        var space = Space(name: "Project", path: "/tmp/project")
        space.repoKey = repoKey
        return space
    }

    private func makeMergedWork(
        space: Space,
        prNumber: Int = 100,
        baseRefName: String = "nightly",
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
        baseRefName: String = "nightly",
        mergeCommit: String? = nil,
        releases: [(tag: String, draft: Bool, commit: String, assets: [String], annotated: Bool)]
    ) -> String {
        let mergeJSON = mergeCommit.map { "{\"oid\":\"\($0)\"}" } ?? "null"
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
        {"data":{"repository":{"nameWithOwner":"shepherd-app/shepherd","pullRequest":{"number":\(prNumber),"state":"MERGED","baseRefName":"\(baseRefName)","mergeCommit":\(mergeJSON)},"releases":{"nodes":[\(releaseNodes)]}}}}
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

        // Draft release and RC tag must be ignored; annotated valid non-draft nightly tag is resolved.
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
            if command.arguments.contains("graphql") {
                return .json(snapshot)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","behind_by":0}"#)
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
        // Must compare using mergeCommitSHA, never prHeadSHA.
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
                return .json(#"{"status":"behind","behind_by":4}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"identical","behind_by":0}"#)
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

        // Published release is 202701020100, but host runs a *newer* version 202701020500 that is NOT in verified releases.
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
                return .json(#"{"status":"ahead","behind_by":0}"#)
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
        // Never infer containment from newer version/build/date alone!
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
                return .json(#"{"status":"ahead","behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        // 1. Disk bundle rolled back below running build
        let evRollback = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(evRollback.installed == .rolledBack(
            host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1643"),
            previousBuild: "1650"
        ))

        // 2. Different device is distinguished from this host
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

        // First response: only old release exists (not published yet).
        // Second response (after TTL): new release exists and contains mergeCommit.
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
                return .json(self.graphQLJSON(prNumber: 1651, mergeCommit: self.mergeCommitSHA, releases: releases))
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseOldSHA)") {
                return .json(#"{"status":"behind","behind_by":2}"#)
            }
            if command.arguments.contains("repos/shepherd-app/shepherd/compare/\(self.mergeCommitSHA)...\(self.releaseNewSHA)") {
                return .json(#"{"status":"ahead","behind_by":0}"#)
            }
            return ForgeOutput(status: 1)
        }

        // First call fetches GraphQL + compare.
        let ev1 = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(ev1.publication == .notPublished)
        let callsAfterFirst = log.commands.count
        #expect(callsAfterFirst == 2)

        // Within TTL (30s): cache hit, zero extra commands.
        clock.advance(by: 30)
        _ = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.202701011800", diskBuild: "1643",
            runner: runner, lookup: lookup
        )
        #expect(log.commands.count == callsAfterFirst)

        // After TTL expires (stale): refetches and sees the newly published release.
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

    @Test func productionAssemblyTimeoutIsBoundedPreservesUnknownAndDoesNotPoisonCache() async throws {
        let space = makeSpace(repoKey: shepherdRepo)
        let (lead, item) = try makeMergedWork(space: space, prNumber: 1652)
        let lookup = OrchestratorPublicationLookup(ttl: 60, timeout: .milliseconds(80))

        let slowRunner: ForgeService.Runner = { _ in
            try? await Task.sleep(for: .seconds(5))
            return ForgeOutput(status: -2)
        }
        let evTimedOut = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: slowRunner, lookup: lookup
        )
        #expect(evTimedOut.publication == .unknown)
        #expect(evTimedOut.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))

        // Subsequent healthy call succeeds (timeout did not poison cache).
        let fastSnapshot = graphQLJSON(
            prNumber: 1652,
            mergeCommit: mergeCommitSHA,
            releases: [(tag: "nightly-202701020100", draft: false, commit: mergeCommitSHA, assets: ["Shepherd-Nightly.dmg"], annotated: false)]
        )
        let fastRunner: ForgeService.Runner = { _ in .json(fastSnapshot) }
        let evRecovered = await OrchestratorEvidenceStatus.assemble(
            item, in: lead, agents: [], spaces: [space], hostUpdate: nil, edition: .nightly,
            runningBuild: "1650", runningVersion: "0.0.0-nightly.202701020100", diskBuild: "1650",
            runner: fastRunner, lookup: lookup
        )
        #expect(evRecovered.publication == .published(channel: .nightly, version: "0.0.0-nightly.202701020100", build: nil, tag: "nightly-202701020100"))
        #expect(evRecovered.installed == .verified(host: .init(channel: .nightly, version: "0.0.0-nightly.202701020100", build: "1650")))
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
