import Foundation

/// Settings' Keep times applied to the captures folder (`CaptureRetention`), and what Settings
/// shows of it. Runs off the main actor at background priority.
enum CaptureCleaner {
    /// Deletes what `keep` says is past its time; returns how many folders and videos went. Only
    /// real `<id>.capture` folders directly in `root` are touched (`CaptureStore.folders`), the
    /// video is only ever their own `recording.mov`, and a folder in `excluding` (canonical paths:
    /// the capture being recorded or reviewed, one open in a viewer) is left alone. A folder still
    /// without `capture.json` (a crash mid-recording) ages from its creation date.
    @discardableResult
    static func run(root: URL, keep: CaptureKeep, now: Date, excluding: Set<String> = []) -> (folders: Int, videos: Int) {
        var folders = 0, videos = 0
        let fm = FileManager.default
        let skipped = Set(excluding.map { CapturePaths.canonical(URL(fileURLWithPath: $0))?.path ?? $0 })
        for folder in CaptureStore.folders(in: root, finished: false) where !skipped.contains(folder.path) {
            let manifest = try? CaptureStore.read(folder)
            let created = manifest.map(\.createdAt).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                ?? (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            let video = try? CapturePaths.file(CaptureManifest.videoFile, in: folder)
            switch CaptureRetention.decide(age: now.timeIntervalSince(created), hasVideo: video != nil, keep: keep) {
            case .keep: break
            case .deleteVideo:
                if let video, (try? fm.removeItem(at: video)) != nil { videos += 1 }
            case .deleteFolder:
                // Checked again just before: the folder is still a real directory in `root`.
                guard (try? CapturePaths.folder(folder, root: root, finished: false)) == folder else { continue }
                if (try? fm.removeItem(at: folder)) != nil { folders += 1 }
            }
        }
        return (folders, videos)
    }

    /// How many captures there are and their size on disk.
    static func stats(root: URL) -> (count: Int, bytes: Int64) {
        let folders = CaptureStore.folders(in: root, finished: false)
        var bytes: Int64 = 0
        for folder in folders {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            while let file = files?.nextObject() as? URL {
                let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                bytes += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            }
        }
        return (folders.count, bytes)
    }

    /// "23 captures, 412 MB"; "No captures yet".
    static func statsText(count: Int, bytes: Int64) -> String {
        guard count > 0 else { return "No captures yet" }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return (count == 1 ? "1 capture" : "\(count) captures") + ", " + size
    }
}
