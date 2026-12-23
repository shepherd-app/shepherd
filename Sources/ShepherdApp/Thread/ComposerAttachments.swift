import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ShepherdProtocol
import ShepherdRemote

/// Images waiting in a composer (a thread's, or the New thread page's) and the rules a send
/// takes: at most `NativeImage.maxPerSend`, each a raster image of at most `NativeImage.maxBytes`
/// once resized. Dropped, pasted and picked files are resized on the way in
/// (`AppImageDrop.resolve`: longest edge 2000px, JPEG stays JPEG, HEIC becomes JPEG, everything else
/// PNG) before they get here, and `ImageFile` shrinks one still over the byte limit. Pure: files are read off the main actor (`ImageFile.read`) before `add(files:)`.
struct ComposerAttachments: Equatable {
    private(set) var items: [ImageAttachment] = []
    /// Why the last add left something out.
    private var rejection: String?
    /// The composer's `failed` line: why the last add left something out, else what keeps Send
    /// held. An image over the limit stays as a red chip (ThreadImagesComposer) until it is removed.
    var error: String? { rejection ?? oversize.map { Self.oversizeMessage($0.name) } }
    /// The first image over `NativeImage.maxBytes`: Send waits until it is removed.
    var oversize: ImageAttachment? { items.first { $0.isOversize } }

    /// Said after a relaunch in a composer whose draft had attachments: only its words are kept.
    static let unsavedMessage = "Draft attachments weren't saved across app restarts. Attach them again before sending."
    /// The line is about the draft the relaunch brought back: it goes once that draft is emptied or holds an attachment again.
    var saysUnsaved: Bool { rejection == Self.unsavedMessage }

    static func oversizeMessage(_ name: String) -> String {
        "\(name) is over \(NativeImage.maxBytes / 1024 / 1024) MB after resizing. Remove it or send a smaller one."
    }

    var isEmpty: Bool { items.isEmpty }
    /// Images a capture in the draft takes when sent (its contact sheet at least): kept free.
    var reserved = 0
    var isFull: Bool { items.count + reserved >= NativeImage.maxPerSend }
    var ids: [UUID] { items.map(\.id) }
    /// What a send carries.
    var images: [NativeImage] { items.map(\.image) }

    /// Adds what fits, in order. A nil attachment is a file that is not an image.
    mutating func add(_ candidates: [(name: String, attachment: ImageAttachment?)], clearingError: Bool = true) {
        if clearingError { rejection = nil }
        for candidate in candidates {
            guard !isFull else {
                rejection = "At most \(NativeImage.maxPerSend) images per message."
                return
            }
            guard let attachment = candidate.attachment else {
                rejection = "\(candidate.name) is not an image Shepherd can attach."
                continue
            }
            items.append(attachment)
        }
    }

    /// Files already resized by `AppImageDrop.resolve` and read by `ImageFile.read`.
    mutating func add(files: [(URL, ImageFile?)]) {
        add(files.map { ($0.0.lastPathComponent, $0.1.map(ImageAttachment.init)) })
    }

    mutating func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    /// A thumbnail decoded after its image was attached (a restored send's); gone images are left alone.
    mutating func setThumbnail(_ thumbnail: Image, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        items[index] = ImageAttachment(id: item.id, name: item.name, image: item.image, thumbnail: thumbnail, source: item.source, pixels: item.pixels)
    }

    /// Sent: the images went with the message.
    mutating func removeAll() {
        items.removeAll()
    }

    mutating func clearError() {
        rejection = nil
    }

    mutating func reject(_ message: String) { rejection = message }
}

/// Shared by a thread's input paths; only the composer observes attachments and focus
/// requests. Scroll intent is sampled with geometry, without rebuilding the transcript.
@MainActor
@Observable
final class ThreadInput {
    var attachments = ComposerAttachments()
    /// A capture waiting to be sent with the draft (CaptureDraft): one chip, expanded at send.
    var capture: CaptureDraft? {
        didSet { attachments.reserved = capture == nil ? 0 : 1 }
    }
    /// A capture that left with a send, and how many of that send's first images are its own, until the send settles: a
    /// refusal puts the chip back (`ThreadSubmissions.restore`).
    @ObservationIgnored var sentCaptures: [UUID: (draft: CaptureDraft, images: Int)] = [:]
    /// Dropped or pasted images still being read off the main actor: Send and Restore wait for them,
    /// so an image never lands in the draft after the one it was added to.
    private(set) var preparingImages = 0
    var dropTargeted = false
    private(set) var focusRequest = 0
    /// Next or Previous Needing You (⇧⌘↓, ⇧⌘↑) arrived here: the question the thread waits on takes the keyboard with its
    /// first option picked. The composer clears it once the thread shows no question, or is left.
    var landsInQuestion = false
    private(set) var available = false
    @ObservationIgnored private var availableComposers: Set<UUID> = []
    /// How dropped images are resized and read; a test holds it to see Send wait.
    @ObservationIgnored var prepareImages: ([NSItemProvider]) async -> [(URL, ImageFile?)] = { providers in
        await ImageFile.read(await AppImageDrop.resolve(providers))
    }
    @ObservationIgnored private var wheelIntentUntil = Date.distantPast
    @ObservationIgnored private var wheelUpward = false
    /// The scroll view carries a flick's momentum (`ScrollPhase.decelerating`). A restore's lazy stack waits for it to rest as it does for
    /// a hand on the scroll view (`ThreadView.restoreRows`).
    @ObservationIgnored var decelerating = false

    /// Recoil after a downward wheel tick is layout, not a reader scrolling up again.
    func hasWheelIntent(movingUp: Bool) -> Bool {
        Date() <= wheelIntentUntil && movingUp == wheelUpward
    }

    func readerScrolled(upward: Bool) {
        wheelUpward = upward
        wheelIntentUntil = Date().addingTimeInterval(0.35)
    }

    /// One thread can be shown in more than one composer: it takes input while any of them does.
    func setAvailable(_ available: Bool, for owner: UUID) {
        if available { availableComposers.insert(owner) } else { availableComposers.remove(owner) }
        let hasComposer = !availableComposers.isEmpty
        guard self.available != hasComposer else { return }
        self.available = hasComposer
    }

    func focus() {
        guard available else { return }
        focusRequest += 1
    }

    /// `imagesSupported` overrides the thread's own `sendImages` (a Project's owner decides before it has a coordinator).
    func attach(_ providers: [NSItemProvider], store: NativeThreadStore, localFiles: Bool, imagesSupported: Bool? = nil) {
        guard available else { return }
        attachments.clearError()
        let session = store.session?.piSessionID
        let supportsImages = imagesSupported ?? store.supportedActions.contains("sendImages")
        preparingImages += 1
        let prepare = prepareImages
        Task {
            let files = await prepare(providers)
            preparingImages -= 1
            // An initial session does not replace the draft the user already started, and a host that restarted meanwhile (a new
            // pi process for the same conversation) keeps the image; only another conversation does not get it. Leaving the
            // thread during the read changes nothing: the draft it goes in is the thread's. A thread whose history was released
            // meanwhile has no session and no actions until it is pulled again, so it takes what it took at the drop.
            let released = session != nil && store.session == nil
            guard released || session == nil || store.session?.piSessionID == session else { return }
            add(files: files, store: store, localFiles: localFiles, imagesSupported: released ? supportsImages : imagesSupported)
        }
    }

    /// An image from the thread (the viewer's Add to message) goes in the composer like a dropped one: the same limits, no file.
    func add(images: [ViewerImage], store: NativeThreadStore) {
        guard store.supportedActions.contains("sendImages") else {
            attachments.reject("This agent does not support image attachments.")
            return
        }
        attachments.add(images.map { image in
            (image.name, ImageAttachment(name: image.name, image: NativeImage(mimeType: image.mimeType, data: image.data, name: image.name),
                                         thumbnail: image.picture.map { Image(nsImage: $0) }, pixels: image.pixels))
        })
        focus()
    }

    func add(urls: [URL], store: NativeThreadStore, localFiles: Bool, imagesSupported: Bool? = nil) {
        add(files: urls.map { ($0, ImageFile(url: $0)) }, store: store, localFiles: localFiles, imagesSupported: imagesSupported)
    }

    /// Each URL with what it read as an image (nil where it is not one).
    func add(files: [(URL, ImageFile?)], store: NativeThreadStore, localFiles: Bool, imagesSupported: Bool? = nil) {
        var rejection: String?
        for (url, file) in files {
            if let file {
                let image = ImageAttachment(file)
                guard imagesSupported ?? store.supportedActions.contains("sendImages") else {
                    rejection = "This agent does not support image attachments."
                    continue
                }
                attachments.add([(url.lastPathComponent, image)])
                if let error = attachments.error { rejection = error }
            } else if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
                rejection = "\(url.lastPathComponent) is not an image Shepherd can attach."
            } else if !localFiles {
                rejection = "Files cannot be attached to a remote thread yet. Images are supported."
            } else if url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) {
                // Folders and bundles (an .xccrashpoint) go too: pi gets the path and reads inside.
                store.attach(files: [NativeAttachedFile(name: url.lastPathComponent, path: url.path)])
            } else {
                rejection = "\(url.lastPathComponent) is not a readable file."
            }
        }
        if let rejection { attachments.reject(rejection) }
    }
}

/// What an attachment reads from its file, off the main actor: the bytes, the pixel size from the
/// header, and a thumbnail decoded no larger than the thread's own (ImageIO scales while decoding,
/// so a 2000px drop is never decoded at full size, let alone three times). nil when the file is
/// not a raster image.
struct ImageFile: Sendable {
    /// Each URL with what it read as an image (nil where it is not one), read and decoded off the
    /// main actor: a few dropped screenshots must not freeze the composer.
    static func read(_ urls: [URL]) async -> [(URL, ImageFile?)] {
        await Task.detached(priority: .userInitiated) {
            let interval = AppSignposts.input.beginInterval("attachment read")
            defer { AppSignposts.input.endInterval("attachment read", interval) }
            return urls.map { ($0, ImageFile(url: $0)) }
        }.value
    }

    let url: URL
    let data: Data
    let mimeType: String
    let pixels: CGSize?
    let thumbnail: CGImage?

    init?(url: URL) {
        guard let named = UTType(filenameExtension: url.pathExtension.lowercased()), named.conforms(to: .image),
              var data = try? Data(contentsOf: url), var source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        // What the bytes are, not what the name says: pi and the model take the declared type at its word.
        var mimeType = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredMIMEType } ?? ""
        // A type a send cannot name is re-encoded as the iPhone's and iPad's images are.
        if !NativeImage.threadMimeTypes.contains(mimeType) {
            guard let prepared = try? NativeImagePreparation.prepare(data, name: url.lastPathComponent),
                  let reread = CGImageSourceCreateWithData(prepared.data as CFData, nil) else { return nil }
            (data, mimeType, source) = (prepared.data, prepared.mimeType, reread)
        }
        // Still over one image's limit after the drop's resize (a photo saved as PNG): shrunk as the iPhone and iPad
        // shrink it. When that fails it stays as it is, a red chip.
        if data.count > NativeImage.maxBytes, let prepared = try? NativeImagePreparation.prepare(data, name: url.lastPathComponent),
           let reread = CGImageSourceCreateWithData(prepared.data as CFData, nil) {
            (data, mimeType, source) = (prepared.data, prepared.mimeType, reread)
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        self.url = url
        self.data = data
        self.mimeType = mimeType
        pixels = CGSize(width: width, height: height)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Int(ThreadImageLoad.thumbnailPixels)]
        thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// A background, never an ancestor gesture: text selection and foreground controls retain
/// their clicks. No keyboard interception is needed to reclaim the field.
struct ThreadInputBackground: View {
    let input: ThreadInput

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .onTapGesture { input.focus() }
            .accessibilityHidden(true)
    }
}

struct ThreadInputDrop: ViewModifier {
    @Bindable var input: ThreadInput
    let store: NativeThreadStore
    let localFiles: Bool
    var imagesSupported: Bool? = nil

    func body(content: Content) -> some View {
        content.onDrop(of: [.image, .fileURL], isTargeted: $input.dropTargeted) { providers in
            guard input.available else { return false }
            input.attach(providers, store: store, localFiles: localFiles, imagesSupported: imagesSupported)
            return true
        }
    }
}

/// A resized image waiting in a composer. `image.data` is the bytes pi will receive; the
/// thumbnail is decoded once, here.
struct ImageAttachment: Identifiable, Equatable {
    let id: UUID
    let name: String
    let image: NativeImage
    let thumbnail: Image?
    /// The file it was read from, when it came from one: Show in Finder opens it.
    let source: URL?
    /// Pixels, for the viewer's "1170 × 2532".
    let pixels: CGSize?

    init(id: UUID = UUID(), name: String, image: NativeImage, thumbnail: Image? = nil, source: URL? = nil, pixels: CGSize? = nil) {
        self.id = id
        self.name = name
        self.image = image
        self.thumbnail = thumbnail
        self.source = source
        self.pixels = pixels
    }

    var isOversize: Bool { image.data.count > NativeImage.maxBytes }

    /// "1.4 MB", and "3.1 MB, over 2 MB" for an image Send cannot take.
    var sizeLabel: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(image.data.count), countStyle: .file)
        return isOversize ? "\(size), over \(NativeImage.maxBytes / 1024 / 1024) MB" : size
    }

    /// nil when the file is not a raster image.
    init?(url: URL) {
        guard let file = ImageFile(url: url) else { return nil }
        self.init(file)
    }

    init(_ file: ImageFile) {
        self.init(name: file.url.lastPathComponent, image: NativeImage(mimeType: file.mimeType, data: file.data),
                  thumbnail: file.thumbnail.map { Image(nsImage: NSImage(cgImage: $0, size: .zero)) }, source: file.url, pixels: file.pixels)
    }

    /// The thumbnail is derived from `image`, so identity and bytes say everything.
    static func == (a: ImageAttachment, b: ImageAttachment) -> Bool {
        a.id == b.id && a.name == b.name && a.image == b.image
    }
}
