import Foundation
import ShepherdProtocol
import ShepherdRemote

/// The icon a person chose for a space: `.shepherd/icon.png` in its folder, the only file this writes or removes.
public enum SpaceIconFile {
    static let path = ".shepherd/icon.png"
    static let byteLimit = 512 * 1024

    /// The PNG to save for an image file a person chose; an SVG is redrawn from its plain shapes.
    public static func prepared(_ data: Data, name: String) -> Data? {
        name.lowercased().hasSuffix(".svg") ? SidebarIconResolver.thumbnail(data, path: "icon.svg", pixels: SpaceIconImage.pixels) : SpaceIconImage.png(data)
    }

    /// Saves `png`, or with nil removes the chosen icon. A link in the way is refused, never followed.
    static func set(_ png: Data?, in folder: String) throws {
        if let png {
            guard png.count <= byteLimit, SidebarIconResolver.thumbnail(png, path: path) != nil else {
                throw ProjectFileError("invalid_icon", "That image can't be used as an icon.")
            }
        }
        guard let real = realpath((folder as NSString).expandingTildeInPath, nil) else { throw unavailable }
        defer { free(real) }
        let root = open(real, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw unavailable }
        defer { close(root) }
        var volume = statfs()
        guard fstatfs(root, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ProjectFileError("unavailable", "Icons work only for a space on the Mac's own disks, not a network one.")
        }
        if png != nil, mkdirat(root, ".shepherd", 0o755) != 0, errno != EEXIST { throw failed }
        let parent = openat(root, ".shepherd", O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        if parent < 0, errno == ENOENT, png == nil { return }
        guard parent >= 0 else { throw ProjectFileError("unsafe_path", "The space's .shepherd folder is a link, so its icon can't be changed here.") }
        defer { close(parent) }
        var info = stat()
        let exists = fstatat(parent, "icon.png", &info, AT_SYMLINK_NOFOLLOW) == 0
        guard !exists || (info.st_mode & S_IFMT) == S_IFREG else {
            throw ProjectFileError("unsafe_path", "\(path) isn't an ordinary file, so it can't be changed here.")
        }
        guard let png else {
            if exists, unlinkat(parent, "icon.png", 0) != 0 { throw failed }
            return
        }
        let temporary = ".icon-" + UUID().uuidString
        let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, exists ? info.st_mode & 0o777 : 0o644)
        guard fd >= 0 else { throw failed }
        defer { unlinkat(parent, temporary, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: png)
            try file.close()
        } catch { throw failed }
        guard renameat(parent, temporary, parent, "icon.png") == 0 else { throw failed }
    }

    private static let unavailable = ProjectFileError("unavailable", "The space's folder isn't available.")
    private static let failed = ProjectFileError("write_failed", "Couldn't save the icon in the space's folder.")
}
