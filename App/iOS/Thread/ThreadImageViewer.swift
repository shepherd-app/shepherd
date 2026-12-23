import SwiftUI
import UIKit
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

// An image open full size (GXImageViewer, on touch): the images of one message, shown one at a time over the thread, stepped with the
// arrows (beside the picture on a wide screen, in the pill on a phone). Each is fetched as it is reached, the one shown and the next, from
// the same `NativeThreadImages` the thumbnails read, and decoded off the main thread no larger than the screen can show.

/// The viewer's state: which images and which one is showing.
@MainActor @Observable
final class ThreadImageViewerState: Identifiable {
    enum Slot {
        case loading(name: String, ref: NativeImageRef)
        case ready(name: String, ref: NativeImageRef, data: Data, picture: UIImage)
        case failed(name: String, ref: NativeImageRef, message: String)

        var name: String {
            switch self {
            case .loading(let name, _), .ready(let name, _, _, _), .failed(let name, _, _): name
            }
        }
    }

    /// Longest side a picture is decoded to for the viewer: a screen's width at 3x, or an iPad's whole screen at 2x.
    static let pixels = 2400

    private(set) var slots: [Slot]
    private(set) var index: Int
    /// The line the viewer speaks: "Sent by you", "From the agent".
    let origin: String
    @ObservationIgnored private let images: NativeThreadImages?
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    /// The thread's fetch run the slots were last asked in, and those a failed fetch left (`follow`).
    @ObservationIgnored private var askedRun: Int?
    @ObservationIgnored private var lost: Set<Int> = []

    init(set: ThreadImageSet, index: Int, images: NativeThreadImages?) {
        slots = zip(set.refs, set.names).map { Slot.loading(name: $1, ref: $0) }
        self.index = set.refs.indices.contains(index) ? index : 0
        origin = set.origin
        self.images = images
        askedRun = images?.runs.count
        reach()
    }

    var count: Int { slots.count }
    var current: Slot? { slots.indices.contains(index) ? slots[index] : nil }
    var position: String? { slots.count > 1 ? "\(index + 1) of \(slots.count)" : nil }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index + 1 < slots.count }

    func previous() { if hasPrevious { index -= 1; reach() } }
    func next() { if hasNext { index += 1; reach() } }

    /// The thread's fetch run now; nil for images that are all here.
    var run: Int? { images?.runs.count }

    /// The thread is fetching again: what was stopped is asked for, and what failed on the way is tried once more.
    func follow() {
        guard run != askedRun else { return }
        askedRun = run
        close()
        for position in lost {
            if case .failed(let name, let ref, _) = slots[position] { slots[position] = .loading(name: name, ref: ref) }
        }
        lost.removeAll()
        reach()
    }

    func retry() {
        guard case .failed(let name, let ref, _)? = current else { return }
        slots[index] = .loading(name: name, ref: ref)
        reach()
    }

    /// Stops what is still being fetched (the viewer closed).
    func close() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    /// Fetches the image shown and the next one, so stepping forward finds it ready.
    private func reach() {
        for position in [index, index + 1] where slots.indices.contains(position) {
            guard case .loading(let name, let ref) = slots[position], tasks[position] == nil else { continue }
            guard let images else { slots[position] = .failed(name: name, ref: ref, message: "This image can't be shown."); continue }
            tasks[position] = Task { [weak self] in
                let outcome = await images.image(ref)
                guard !Task.isCancelled else { return }
                var picture: UIImage?
                if case .image(let data) = outcome {
                    let pixels = Self.pixels
                    picture = await Task.detached(priority: .userInitiated) { ThreadThumbnails.decode(data, longestSide: pixels) }.value
                }
                guard !Task.isCancelled, let self else { return }
                self.tasks[position] = nil
                guard self.slots.indices.contains(position), case .loading = self.slots[position] else { return }
                switch outcome {
                case .image(let data):
                    self.slots[position] = picture.map { .ready(name: name, ref: ref, data: data, picture: $0) }
                        ?? .failed(name: name, ref: ref, message: "This image can't be shown.")
                case .unavailable:
                    self.slots[position] = .failed(name: name, ref: ref, message: "This image isn't in the thread any more.")
                case .failed(let why):
                    self.lost.insert(position)
                    self.slots[position] = .failed(name: name, ref: ref, message: why)
                // Stays loading until the thread fetches again (`follow`).
                case .cancelled:
                    break
                }
            }
        }
    }
}

/// The viewer over the thread: a tap on the scrim, or the pill's close, closes it. `addToMessage` puts the shown picture in the composer.
struct ThreadImageViewer: View {
    let state: ThreadImageViewerState
    let addToMessage: (Data, String) -> Void
    let close: () -> Void

    private static func facts(_ ref: NativeImageRef, bytes: Int?) -> String {
        let size = bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        let dimensions = ref.width.flatMap { width in ref.height.map { "\(width) × \($0)" } }
        return ([dimensions, ref.format, size].compactMap { $0 }).joined(separator: " · ")
    }

    var body: some View {
        Group {
            if let slot = state.current {
                switch slot {
                case .ready(let name, let ref, let data, let picture):
                    viewer(name: name, ref: ref, content: .picture(Image(uiImage: picture)), facts: Self.facts(ref, bytes: data.count),
                           copy: { UIPasteboard.general.image = picture },
                           add: { addToMessage(data, name); close() }, retry: nil)
                case .loading(let name, let ref):
                    viewer(name: name, ref: ref, content: .loading, facts: "", copy: nil, add: nil, retry: nil)
                case .failed(let name, let ref, let message):
                    viewer(name: name, ref: ref, content: .failed(message), facts: "", copy: nil, add: nil, retry: { state.retry() })
                }
            }
        }
        .onChange(of: state.run, initial: true) { state.follow() }
    }

    private func viewer(name: String, ref: NativeImageRef, content: SHImageViewer.Content, facts: String, copy: (() -> Void)?,
                        add: (() -> Void)?, retry: (() -> Void)?) -> some View {
        SHImageViewer(name: name, facts: facts, position: state.position, content: content, caption: state.origin,
                      previous: state.hasPrevious ? { state.previous() } : nil, next: state.hasNext ? { state.next() } : nil,
                      copy: copy, addToMessage: add, retry: retry,
                      pixels: ref.width.flatMap { width in ref.height.map { CGSize(width: width, height: $0) } },
                      close: close)
            .id("\(name)/\(state.index)")
    }
}

/// What a thread needs to draw its images and open one: the store's `NativeThreadImages` for the rows, and the viewer over the screen.
struct ThreadImagesHost: ViewModifier {
    let ref: AgentRef
    let store: NativeThreadStore
    @State private var viewer: ThreadImageViewerState?

    func body(content: Content) -> some View {
        let images = store.supportedActions.contains("images") ? store.images : nil
        content
            .environment(\.threadImages, images)
            .environment(\.viewImages, ThreadImageOpener(store: store, hasImages: images != nil) { set, index in
                viewer = ThreadImageViewerState(set: set, index: index, images: images)
            })
            .fullScreenCover(item: $viewer) { state in
                ThreadImageViewer(state: state, addToMessage: { data, name in
                    Task { await ComposerStates.shared.state(for: ref).attach([(data, name)]) }
                }, close: { state.close(); viewer = nil })
                    .presentationBackground(.clear)
            }
    }
}
