import Darwin
import Foundation
import Synchronization

/// An update can retire the app while Codex is still running, even before host handoff. A fresh
/// --tool-hook (or reconnecting tool server) checks the adapter by audit token, but Security also
/// needs a path to its running executable and the signed Info.plist. Keep the inode reachable until
/// the adapter exits. Nothing launches from this directory. Both peers still use LocalPeer as usual.
final class CodexAdapterIdentity: Sendable {
    private struct Entry {
        let parent: FileHandle
        let name: String
        let original: FileHandle
        let directory: Bool

        // Holding the original open also prevents inode reuse. Never follow a substituted component.
        func matches(_ leaf: String) -> Bool {
            var held = stat(), current = stat()
            return fstat(original.fileDescriptor, &held) == 0
                && fstatat(parent.fileDescriptor, leaf, &current, AT_SYMLINK_NOFOLLOW) == 0
                && held.st_dev == current.st_dev && held.st_ino == current.st_ino
        }

        func remove() {
            guard matches(name) else { return }
            // Claim the entry under a fresh name before deleting it. If the original name changed
            // during the check, put it back without overwriting anything and leave it alone.
            let fd = parent.fileDescriptor, claimed = UUID().uuidString
            guard renameatx_np(fd, name, fd, claimed, UInt32(RENAME_EXCL)) == 0 else { return }
            if !matches(claimed) || unlinkat(fd, claimed, directory ? AT_REMOVEDIR : 0) != 0 {
                _ = renameatx_np(fd, claimed, fd, name, UInt32(RENAME_EXCL))
            }
        }
    }

    private let entries = Mutex<[Entry]>([])
    private static let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW

    /// A handler instead of SIG_IGN so exec restores the child's default disposition. All work
    /// runs on a dispatch queue, serialized with setup and ordinary exit by the same lock.
    func terminationSources() -> [DispatchSourceSignal] {
        [SIGTERM, SIGHUP].map { number in
            signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in
                remove()
                signal(number, SIG_DFL)
                raise(number)
            }
            source.activate()
            return source
        }
    }

    /// A read-only or different volume may not permit a hard link. Keep normal verification
    /// and safe idle refresh there. A failed check still blocks the call.
    func prepare(_ executable: URL, in temporary: URL = FileManager.default.temporaryDirectory) {
        entries.withLock { owned in
            let fd = open(temporary.path, Self.directoryFlags)
            guard fd >= 0 else { return }
            let base = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            func directory(_ name: String, under parent: FileHandle) throws -> FileHandle {
                guard mkdirat(parent.fileDescriptor, name, 0o700) == 0 else { throw Failure() }
                let fd = openat(parent.fileDescriptor, name, Self.directoryFlags)
                guard fd >= 0 else { throw Failure() }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                owned.append(Entry(parent: parent, name: name, original: handle, directory: true))
                return handle
            }
            func copyInfo(from contents: URL, to parent: FileHandle) throws {
                let name = "Info.plist"
                let data = try Data(contentsOf: contents.appendingPathComponent(name))
                let fd = openat(parent.fileDescriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure() }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                owned.append(Entry(parent: parent, name: name, original: file, directory: false))
                try file.write(contentsOf: data)
            }
            func retain(_ source: URL, under parent: FileHandle) throws {
                let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw Failure() }
                let original = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var info = stat()
                let name = source.lastPathComponent
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      linkat(AT_FDCWD, source.path, parent.fileDescriptor, name, 0) == 0 else { throw Failure() }
                let entry = Entry(parent: parent, name: name, original: original, directory: false)
                guard entry.matches(name) else { throw Failure() }
                owned.append(entry)
            }
            do {
                let root = try directory(".shepherd-" + UUID().uuidString, under: base)
                let parent = executable.deletingLastPathComponent()
                if parent.lastPathComponent == "MacOS", parent.deletingLastPathComponent().lastPathComponent == "Contents" {
                    let app = try directory("Adapter.app", under: root)
                    let contents = try directory("Contents", under: app)
                    try copyInfo(from: parent.deletingLastPathComponent(), to: contents)
                    try retain(executable, under: directory("MacOS", under: contents))
                } else {
                    try retain(executable, under: root)
                }
            } catch {
                for entry in owned.reversed() { entry.remove() }
                owned.removeAll()
            }
        }
    }

    private struct Failure: Error {}

    func remove() {
        entries.withLock { owned in
            for entry in owned.reversed() { entry.remove() }
            owned.removeAll()
        }
    }
}
