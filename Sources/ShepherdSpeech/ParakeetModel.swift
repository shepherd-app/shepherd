import Foundation
import FluidAudio
import ShepherdProtocol

/// Parakeet v3 on this device: the speech model (NVIDIA's parakeet-tdt-0.6b-v3 in Core ML, from FluidInference on
/// Hugging Face) and the small CTC model that makes it listen for the words to know. Downloaded the first time it is
/// asked for, never bundled, into Shepherd's own support folder (`SHEPHERD_SUPPORT_DIR` on a development build), and
/// read from there only: dictation never downloads.
public enum ParakeetModel {
    /// FluidAudio's logger writes transcripts and vocabulary at debug and info, mirrored to the console by default. Before
    /// any of it runs, only faults go anywhere, and to the unified log alone (where their text is private): nothing a
    /// person said or listed is written, in Debug or Release.
    public static let quietLogs: Void = {
        AppLogger.mirrorsToConsole = false
        AppLogger.minimumLevel = .fault
    }()

    /// What Download fetches for the pinned FluidAudio (0.18.5): the int8 encoder, preprocessor, decoder, the v3 joint
    /// and their vocabulary (483,257,242 bytes), and the CTC 110m mel and encoder with their vocabulary and tokenizer
    /// (102,803,869 bytes), as Hugging Face lists them. Settings shows it before anything is on disk.
    public static let downloadBytes: Int64 = 586_061_111

    /// `<support>/speech-models`.
    public static func directory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        ShepherdPaths.supportDirectory(environment: environment).appendingPathComponent("speech-models", isDirectory: true)
    }

    static func speechFolder(in root: URL) -> URL { root.appendingPathComponent(Repo.parakeetV3.folderName, isDirectory: true) }
    static func vocabularyFolder(in root: URL) -> URL {
        root.appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true)
    }

    /// Whether everything dictation loads is on disk and complete under `root`.
    public static func isInstalled(in root: URL) -> Bool {
        _ = quietLogs
        return AsrModels.modelsExist(at: speechFolder(in: root), version: .v3) && CtcModels.modelsExist(at: vocabularyFolder(in: root))
    }

    /// Bytes under `root`, partial downloads included.
    public static func bytesOnDisk(in root: URL) -> Int64 {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walk {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// Fetches what is missing into `root`, then checks it loads. Cancelling the task stops it; what was fetched stays
    /// and the next download resumes from it.
    public static func download(into root: URL) async throws {
        _ = quietLogs
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #if os(iOS)
        // A model the device can fetch again stays out of the person's backups.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folder = root
        try? folder.setResourceValues(excluded)
        #endif
        try await AsrModels.download(to: speechFolder(in: root), version: .v3)
        try await CtcModels.download(to: vocabularyFolder(in: root))
    }
}

/// The loaded models, kept while the app runs so the second dictation starts at once. Loading reads only what is on
/// disk (`loadLocal`, `loadDirect`), so it never reaches the network.
actor ParakeetRuntime {
    static let shared = ParakeetRuntime()

    private var loaded: (root: URL, speech: AsrModels, vocabulary: CtcModels?)?

    func models(in root: URL) async throws -> (speech: AsrModels, vocabulary: CtcModels?) {
        _ = ParakeetModel.quietLogs
        if let loaded, loaded.root == root { return (loaded.speech, loaded.vocabulary) }
        let speech = try AsrModels.loadLocal(from: ParakeetModel.speechFolder(in: root), version: .v3)
        let vocabulary = try? await CtcModels.loadDirect(from: ParakeetModel.vocabularyFolder(in: root))
        loaded = (root, speech, vocabulary)
        return (speech, vocabulary)
    }

    /// Lets the models go (the app went to the background, or the files were removed).
    func unload() { loaded = nil }
}
