import Foundation
@testable import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("GUI resource evidence")
struct GuiResourceEvidenceTests {
    @Test @MainActor func transcriptAggregatesAreNumericOnly() {
        let stores = NativeThreadStores<String>()
        let empty = stores.aggregateTranscriptCounts()
        #expect(empty == (0, 0, 0, 0, 0))
        let store = NativeThreadStore()
        stores.install(store, for: "a")
        let counts = stores.aggregateTranscriptCounts()
        #expect(counts.threads == 1)
        #expect(counts.rows >= 0 && counts.messages >= 0 && counts.retainedBytes >= 0 && counts.cachedParses >= 0)
    }

    @Test func samplesKeepOnlyAllowlistedNumericValues() {
        let sample = GuiResourceEvidence.sample(transcript: [
            "gui.transcript_rows": 12,
            "PRIVATE_PROMPT_SENTINEL": 1,
            "gui.transcript_messages": .infinity,
            "gui.transcript_retained_bytes": -1,
            "app.footprint_bytes": 999
        ])
        #expect(sample["gui.transcript_rows"] == 12)
        #expect(sample["PRIVATE_PROMPT_SENTINEL"] == nil)
        #expect(sample["gui.transcript_messages"] == nil)
        #expect(sample["gui.transcript_retained_bytes"] == nil)
        #expect(sample["app.footprint_bytes"] == nil)
        #expect(sample.values.allSatisfy { $0.isFinite && $0 >= 0 })
        #expect(Set(sample.keys).isSubset(of: GuiResourceEvidence.keys))
    }

    @Test func processStatsAreAvailableWithoutHeapWalk() {
        let sample = GuiResourceEvidence.sample()
        #expect(sample["gui.uptime_seconds", default: 0] > 0)
        #expect(sample["gui.footprint_bytes", default: 0] > 0)
        #expect(sample["gui.vm_region_count", default: 0] > 0)
        #expect(sample["gui.malloc_allocated_bytes", default: 0] > 0)
        #expect(sample["gui.malloc_blocks", default: 0] > 0)
    }

    @Test func evidenceKeysNeverEnterOutgoingResourceReports() {
        #expect(GuiResourceEvidence.keys.isDisjoint(with: ShepherdDiagnostics.resourceKeys))
        let sample = GuiResourceEvidence.sample(transcript: ["gui.transcript_rows": 3])
        #expect(ShepherdDiagnostics.resourceValues(sample).isEmpty)
    }

    @Test func recorderBoundsSamplesAndBytesOnScratchOnly() async throws {
        let dir = try makeScratchDirectory("gui-evidence")
        let recorder = GuiResourceEvidence.Recorder(directory: dir)
        #expect(await recorder.read().isEmpty)
        for index in 0..<(GuiResourceEvidence.maxSamples + 5) {
            await recorder.append(["gui.uptime_seconds": Double(index), "PRIVATE_SENTINEL": 1])
        }
        let samples = await recorder.read()
        #expect(samples.count == GuiResourceEvidence.maxSamples)
        #expect(samples.first?["gui.uptime_seconds"] == 5)
        #expect(samples.last?["gui.uptime_seconds"] == Double(GuiResourceEvidence.maxSamples + 4))
        #expect(samples.allSatisfy { $0["PRIVATE_SENTINEL"] == nil })
        let data = try Data(contentsOf: dir.appendingPathComponent(GuiResourceEvidence.fileName))
        #expect(data.count <= GuiResourceEvidence.maxBytes)
        #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE_SENTINEL"))
    }

    @Test func recorderSurvivesMissingAndCorruptFiles() async throws {
        let dir = try makeScratchDirectory("gui-evidence")
        let recorder = GuiResourceEvidence.Recorder(directory: dir)
        #expect(await recorder.read().isEmpty)
        try Data("not json".utf8).write(to: dir.appendingPathComponent(GuiResourceEvidence.fileName))
        #expect(await recorder.read().isEmpty)
        await recorder.append(["gui.uptime_seconds": 1])
        #expect(await recorder.read().count == 1)
        let gone = dir.appendingPathComponent("gone")
        let missing = GuiResourceEvidence.Recorder(directory: gone)
        await missing.append(["gui.uptime_seconds": 2])
        #expect(!FileManager.default.fileExists(atPath: gone.path))
    }

    @Test func recordSamplesTheProcessOnTheRecorder() async throws {
        let dir = try makeScratchDirectory("gui-evidence")
        let recorder = GuiResourceEvidence.Recorder(directory: dir)
        await recorder.record(transcript: ["gui.transcript_rows": 4])
        let samples = await recorder.read()
        #expect(samples.count == 1)
        #expect(samples.first?["gui.transcript_rows"] == 4)
        #expect((samples.first?["gui.footprint_bytes"] ?? 0) > 0)
        #expect((samples.first?["gui.vm_region_count"] ?? 0) > 0)
    }

    @Test func oversizedFilesAreRefusedWithoutLoading() async throws {
        let dir = try makeScratchDirectory("gui-evidence")
        let file = dir.appendingPathComponent(GuiResourceEvidence.fileName)
        try Data(repeating: 0x5b, count: GuiResourceEvidence.maxBytes + 1).write(to: file)
        let recorder = GuiResourceEvidence.Recorder(directory: dir)
        #expect(await recorder.read().isEmpty)
    }

    @Test func samplingOverheadStaysBounded() {
        let clock = ContinuousClock()
        let iterations = 100
        let elapsed = clock.measure {
            for _ in 0..<iterations { _ = GuiResourceEvidence.sample() }
        }
        let average = elapsed / iterations
        #expect(average < .milliseconds(50), "one sample took \(average), expected microseconds")
    }
}
