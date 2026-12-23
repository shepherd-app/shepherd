import Foundation
import Observation
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// Settings ▸ Instructions and Settings ▸ Pi: Shepherd's root instructions, kept by this Mac's
/// host (`InstructionsStore`). They are the fleet's: a save here is carried to every other Mac by
/// the host's sync (`fleet.sync.v1`), and a save another Mac made arrives the same way, so this
/// page edits one copy and knows nothing about the other Macs.
@MainActor
@Observable
final class InstructionsModel {
    // MARK: Loaded

    /// This Mac's files, nil until they are read.
    private(set) var local: InstructionsSnapshot?
    /// The instructions that came over from the user's pi into Shepherd's pi home (`AGENTS.md`,
    /// `APPEND_SYSTEM.md`), which Pi already reads from there: offered to adopt as
    /// Shepherd's own while Shepherd's file is empty (the extension omits an identical copy, so
    /// adopting never doubles it).
    private(set) var imported: [InstructionFile: ImportedInstructions] = [:]
    /// Shepherd's pi home, read for `imported`; nil reads none (hosts, previews).
    @ObservationIgnored var piHome: URL?

    struct ImportedInstructions: Equatable {
        /// The file's name as pi calls it ("AGENTS.md", "CLAUDE.md").
        var name: String
        var path: String
        var text: String
    }

    // MARK: Page

    var file: InstructionFile = .agents
    /// The editor drill-in is open on `file` (the list is showing otherwise).
    var editing = false
    /// The editor's text for a file while it differs from what is saved.
    private(set) var drafts: [InstructionFile: String] = [:]
    private(set) var busy = false
    /// What went wrong with the last save or restore, in words.
    private(set) var problem: String?

    @ObservationIgnored private var editRevisions: [InstructionFile: Int] = [:]
    @ObservationIgnored private let request: (RemoteInstructionsRequest) async throws -> InstructionsSnapshot

    /// `store`: a test's own files for This Mac while no host is connected; the app's are its host's.
    init(store: InstructionsStore? = nil, remoteHosts: RemoteHostStore,
         request: ((RemoteInstructionsRequest) async throws -> InstructionsSnapshot)? = nil) {
        self.request = request ?? { request in
            if let host = try await remoteHosts.thisMacHost() { return try await host.instructions(request) }
            guard let store else { throw BackgroundHostClient.HostStarting() }
            return try await Task.detached(priority: .userInitiated) {
                switch request {
                case .fetch: return store.snapshot()
                case .save(let file, let content, let origin, let sync):
                    return try store.save(file, content: content, origin: origin.isEmpty ? nil : origin, sync: sync)
                case .restore(let revisionID, let origin):
                    return try store.restore(revisionID: revisionID, origin: origin.isEmpty ? nil : origin)
                }
            }.value
        }
    }

    // MARK: Reading

    /// Reads This Mac's files (the page opening).
    func refresh() async {
        await reloadLocal()
    }

    /// This Mac's files changed outside the editor (a remote client's save, a suggestion added or
    /// taken back, a save another Mac in the fleet made): the page shows them at once, and a draft
    /// keeps a line added at the end.
    func localChanged(_ snapshot: InstructionsSnapshot) {
        show(snapshot)
    }

    /// `written`: the file this page has just saved or restored, whose draft `save` and `restore` settle.
    private func show(_ snapshot: InstructionsSnapshot, written: InstructionFile? = nil) {
        let old = local
        var new = snapshot
        if let old {
            for file in InstructionFile.allCases where file != written && old[file] != new[file] {
                guard let draft = drafts[file] else { continue }
                // An unreadable file arrives as empty text: keep what the draft was made from, so
                // the repaired file is compared with that and not added to the draft a second time.
                if new.historyProblem != nil, new[file].isEmpty {
                    new[file] = old[file]
                    continue
                }
                let rebased = InstructionsText.rebased(draft, from: old[file], to: new[file])
                drafts[file] = rebased == new[file] ? nil : rebased
            }
        }
        local = new
    }

    /// This Mac's files changed where they are kept (the background host's, as its client).
    func localFilesChanged() async {
        if let snapshot = try? await request(.fetch) { localChanged(snapshot) }
    }

    /// The saved text of a file, nil while it is unknown.
    func saved(_ file: InstructionFile) -> String? { local?[file] }

    /// What the editor shows: the draft, else the saved text.
    func text(_ file: InstructionFile) -> String {
        drafts[file] ?? saved(file) ?? ""
    }

    func setText(_ text: String, file: InstructionFile) {
        editRevisions[file, default: 0] += 1
        let draft: String? = !busy && text == saved(file) ? nil : text
        if drafts[file] != draft { drafts[file] = draft }
    }

    func isEdited(_ file: InstructionFile) -> Bool { drafts[file] != nil }

    /// Where This Mac keeps a file, for the editor's header; nil while it is unknown.
    func path(of file: InstructionFile) -> String? { local?.path(of: file) }

    // MARK: Side column

    /// The open file's saves, newest first.
    func history() -> [InstructionHistoryEntry] {
        local?.history.filter { $0.file == file } ?? []
    }

    // MARK: Saving

    var canSave: Bool { !busy && isEdited(file) }

    /// Saves the open file; the host's sync carries it to every other Mac.
    func save() async {
        let file = file
        guard drafts[file] != nil, !busy else { return }
        await run {
            // The host couldn't read a file: if it has been repaired, the draft takes its text first.
            if self.local?.historyProblem != nil { self.localChanged(try await self.request(.fetch)) }
            guard let text = self.drafts[file] else { return }
            let revision = self.editRevisions[file, default: 0]
            do {
                self.show(try await self.request(.save(file: file, content: text, origin: "", sync: false)), written: file)
            } catch {
                // A refusal can mean a file broke since the page read it; the next save then reads first.
                await self.localFilesChanged()
                throw error
            }
            if self.editRevisions[file, default: 0] == revision { self.drafts[file] = nil }
        }
    }

    /// Drops the open file's unsaved changes.
    func revert() {
        editRevisions[file, default: 0] += 1
        drafts[file] = busy ? saved(file) : nil
    }

    /// Puts a saved version back, as a new save.
    func restore(_ entry: InstructionHistoryEntry) async {
        let revision = editRevisions[entry.file, default: 0]
        await run {
            self.show(try await self.request(.restore(revisionID: entry.id, origin: "")), written: entry.file)
            if self.editRevisions[entry.file, default: 0] == revision { self.drafts[entry.file] = nil }
        }
    }

    func dismissProblem() {
        problem = nil
    }

    // MARK: Private

    private func run(_ body: @escaping () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            try await body()
        } catch {
            problem = Self.describe(error)
        }
    }

    private func reloadLocal() async {
        await localFilesChanged()
        if let piHome {
            imported = await Task.detached(priority: .userInitiated) { Self.imported(in: piHome) }.value
        }
    }

    /// What pi reads from its own agent folder, when the copy there is a file with something in it.
    nonisolated static func imported(in piHome: URL) -> [InstructionFile: ImportedInstructions] {
        var found: [InstructionFile: ImportedInstructions] = [:]
        let files: [(InstructionFile, URL?)] = [(.agents, YourPiFiles.contextFile(in: piHome)), (.appendSystem, piHome.appendingPathComponent("APPEND_SYSTEM.md"))]
        for (file, url) in files {
            guard let url, let text = try? String(contentsOf: url, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            found[file] = ImportedInstructions(name: url.lastPathComponent, path: url.path, text: text)
        }
        return found
    }

    /// The imported copy of `file` to offer while Shepherd's own is empty on This Mac.
    func adoptable(_ file: InstructionFile) -> ImportedInstructions? {
        guard let saved = saved(file), saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isEdited(file) else { return nil }
        return imported[file]
    }

    /// Adopt: the imported copy becomes the editor's draft, to save as Shepherd's own.
    func adoptImported(_ file: InstructionFile) {
        guard let copy = imported[file] else { return }
        setText(copy.text, file: file)
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? RemoteHostClientError {
            switch failure {
            case .rejected(_, let message): return message
            default: return "The host didn't answer. Try again once it's connected."
            }
        }
        if let failure = error as? InstructionsStore.StoreError { return failure.description }
        return error.localizedDescription
    }
}
