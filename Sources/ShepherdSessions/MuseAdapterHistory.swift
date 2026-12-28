import Foundation

/// Muse owns its native session. Shepherd owns a parallel, portable transcript for paging,
/// switching harnesses and reopening a thread without replaying MSP events as new turns.
final class MuseHistory {
    private let transcript: AdapterTranscript
    private let binding: URL
    private(set) var nativeID: String?
    private(set) var handoff: String?
    /// The name of Shepherd's folder the native session sits in (`MuseTools.workspace`), which can't change once it has
    /// started; nil for one that sits in the thread's folder.
    var workspace: String?

    var session: String { transcript.session }
    var file: URL { transcript.file }

    init(home: URL, session: String, seed: URL?) throws {
        transcript = try AdapterTranscript(home: home, session: session)
        binding = transcript.directory.appendingPathComponent(session + ".msp.json")
        if FileManager.default.fileExists(atPath: binding.path) {
            guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: binding)) as? MuseFrame,
                  seed != nil || HarnessHistory.nativeID(saved["sessionId"]) != nil else {
                throw MuseFailure("Invalid Muse Code session binding.")
            }
            nativeID = HarnessHistory.nativeID(saved["sessionId"])
            handoff = saved["handoff"] as? String
            // It becomes part of a path.
            workspace = (saved["workspace"] as? String).flatMap { $0.count == 16 && $0.allSatisfy(\.isHexDigit) ? $0 : nil }
        }
        if let seed {
            do {
                // Stable MSP has no import method: the history goes with the first message, and never starts a turn.
                if let addition = try transcript.addition(from: seed, canResume: nativeID != nil, markingResults: [MuseShellOutput.read: true]) {
                    if addition.whole { (nativeID, handoff, workspace) = (nil, nil, nil) }
                    handoff = (handoff ?? "") + addition.quoted
                    transcript.adopt(addition)
                }
            } catch is AdapterTranscript.InvalidSeed {
                throw MuseFailure("Invalid Muse Code handoff.")
            }
        }
    }

    func bind(_ id: String) throws {
        nativeID = id
        var saved: MuseFrame = ["sessionId": id]
        saved["handoff"] = handoff
        saved["workspace"] = workspace
        try AdapterTranscript.save(JSONSerialization.data(withJSONObject: saved), at: binding)
        if handoff != nil || !transcript.exists { try transcript.save() }
    }

    func reduceHandoff() throws -> Bool {
        guard let handoff, let nativeID else { return false }
        guard let quote = try HarnessHistory.repacked(transcript.lines, bytes: handoff.utf8.count, resumed: false) else { return false }
        self.handoff = quote
        try bind(nativeID)
        return true
    }

    /// Whether the transcript holds this call with no result: a replayed first sighting must not save it again.
    func hasOpenCall(_ id: String) -> Bool { transcript.openCalls().contains { $0.id == id } }

    func append(_ message: MuseFrame) throws {
        try transcript.append(message)
        if message["role"] as? String == "user", handoff != nil, let nativeID {
            handoff = nil
            try bind(nativeID)
        }
    }

    func page(_ request: MuseFrame) throws -> MuseFrame {
        var page = try transcript.page(request)
        page["messages"] = (page["messages"] as? [MuseFrame]).map {
            MuseToolOutput.readable($0.map(MuseShellOutput.readable).map(MuseCall.readable))
        }
        return page
    }
}
