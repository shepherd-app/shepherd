import CryptoKit
import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension SessionServer {
    /// What `project_pin` adds to the brief: the note, or a redacted snapshot of the named text file, read off the server queue.
    /// A Space file must be in a Space linked to this Project on this Mac and is read without following links or leaving it.
    func projectBriefSnapshot(_ id: ProjectID, operation: UUID, source: ProjectBriefItem.Source, text: String?,
                              by coordinator: AgentID?) async throws -> ProjectBriefItem {
        if text != nil, source != .note { throw LogicalProjectsError("invalid_pin", "Pin a note or a file, not both.") }
        let raw: String, label: String
        switch source {
        case .note:
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= Project.maximumBriefNoteBytes else {
                throw LogicalProjectsError("invalid_pin", "A note needs 1…\(Project.maximumBriefNoteBytes) bytes of text.")
            }
            raw = text; label = "Note"
        case .artifact(let path):
            let url = try await enqueue { self.store.url }
            raw = try await readBriefFile {
                guard case .file(let file) = try LogicalProjectDirectory.read(id: id, path: path, beside: url),
                      file.mimeType.hasPrefix("text/"), let text = String(data: file.data, encoding: .utf8) else {
                    throw LogicalProjectsError("unsupported_file", "Only UTF-8 text files can be pinned.")
                }
                return text
            }
            label = "Project files/" + path
        case .file(let spaceID, let path):
            let (root, name) = try await enqueue { () throws -> (String, String) in
                let p = try self.runtimeProject(id)
                guard p.linkedSpaces.contains(where: { $0.spaceID == spaceID && $0.destination == .local }),
                      let space = self.store.state.spaces.first(where: { $0.id == spaceID && !$0.hidden }) else {
                    throw LogicalProjectsError("project_scope", "Pin files only from a Space linked to this Project on this Mac.")
                }
                return ((space.path as NSString).expandingTildeInPath, space.name)
            }
            raw = try await readBriefFile { try ProjectBriefFiles.readText(root: root, path: path) }
            label = name + "/" + path
        }
        let snapshot = NativeRedaction.projectData(raw)
        guard !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LogicalProjectsError("invalid_pin", "That file is empty.") }
        guard snapshot.utf8.count <= Project.maximumBriefBytes else {
            throw LogicalProjectsError("brief_full", "That file exceeds the brief's \(Project.maximumBriefBytes) bytes. Pin a shorter file or a note.")
        }
        let sha = SHA256.hash(data: Data(snapshot.utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(id: operation, source: source, label: label, text: snapshot, sha256: sha,
                     pinnedAt: Date().timeIntervalSince1970 * 1000, pinnedBy: coordinator)
    }

    private func readBriefFile(_ body: @escaping @Sendable () throws -> String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            logicalProjectFiles.async { continuation.resume(with: Result { try body() }) }
        }
    }
}

/// Reads one regular UTF-8 text file inside a Space folder by a relative path. Every component is opened without following
/// links, so neither `..`, an absolute path nor a symlink can leave the folder; hidden entries (`.env`, `.git`) are refused.
enum ProjectBriefFiles {
    static func readText(root: String, path: String, limit: Int = Project.maximumBriefBytes) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, path.utf8.count <= 1024, !path.hasPrefix("/"), !path.utf8.contains(0),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255 }) else {
            throw LogicalProjectsError("invalid_path", "Use a path relative to the Space folder, without '..' or hidden entries.")
        }
        guard let resolved = realpath(root, nil) else { throw unreadable() }
        defer { free(resolved) }
        var fd = open(resolved, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw unreadable() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw unreadable() }
        let device = info.st_dev
        for (index, name) in parts.enumerated() {
            let last = index == parts.count - 1
            // NONBLOCK avoids hanging on a FIFO before fstat rejects it.
            let next = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (last ? 0 : O_DIRECTORY))
            guard next >= 0 else { throw unreadable() }
            close(fd); fd = next
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == (last ? S_IFREG : S_IFDIR),
                  !last || info.st_nlink == 1 else { throw unreadable() }
        }
        guard info.st_size <= limit else { throw LogicalProjectsError("brief_full", "That file exceeds the brief's \(limit) bytes.") }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while bytes.count <= limit {
            let count = Darwin.read(fd, &buffer, min(buffer.count, limit + 1 - bytes.count))
            if count < 0 { if errno == EINTR { continue }; throw unreadable() }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count <= limit else { throw LogicalProjectsError("brief_full", "That file exceeds the brief's \(limit) bytes.") }
        guard let text = String(data: bytes, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else {
            throw LogicalProjectsError("unsupported_file", "Only UTF-8 text files can be pinned.")
        }
        return text
    }

    private static func unreadable() -> LogicalProjectsError {
        LogicalProjectsError("invalid_path", "No regular file at that path inside the Space (links are not followed).")
    }
}
