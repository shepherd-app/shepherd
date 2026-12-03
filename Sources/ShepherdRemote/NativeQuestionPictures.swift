import CoreGraphics
import Foundation
import ImageIO
import Observation
import ShepherdProtocol

/// The drawn pictures of the question in the dock (AskPics), fetched from the host like the thread's images
/// (`NativeThreadImages`) and decoded off the main actor, once each. A picture still being drawn on the host
/// has no image id yet: the dock shows its placeholder until the next snapshot names one.
@MainActor @Observable
public final class NativeQuestionPictures {
    /// One option's picture as the dock draws it.
    public enum Picture: Equatable {
        /// The host is drawing it, or it is on its way.
        case loading
        case drawn(CGImage)

        public static func == (a: Picture, b: Picture) -> Bool {
            switch (a, b) {
            case (.loading, .loading): true
            case (.drawn(let x), .drawn(let y)): x === y
            default: false
            }
        }
    }

    public private(set) var drawn: [String: CGImage] = [:]
    /// Pictures the host no longer serves (or the connection lost): their options show without one.
    public private(set) var missing: Set<String> = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// Fetches started again after the thread's images cancelled them under the dock, by id: bounded, so a store that keeps
    /// cancelling can't keep the dock asking.
    @ObservationIgnored private var retries: [String: Int] = [:]
    static let maxRetries = 3

    public init() {}

    /// What `option` shows: nil for no picture (none, or one that could not be had).
    public func picture(_ option: NativeQuestionOption) -> Picture? {
        guard let picture = option.picture else { return nil }
        guard let id = picture.imageID else { return .loading }
        if missing.contains(id) { return nil }
        return drawn[id].map(Picture.drawn) ?? .loading
    }

    /// Fetches each of `prompt`'s drawn pictures not already here or on its way.
    public func load(_ prompt: NativeQuestionPrompt, from images: NativeThreadImages?) {
        for option in prompt.options {
            guard let ref = option.picture?.image, drawn[ref.id] == nil, !missing.contains(ref.id), tasks[ref.id] == nil else { continue }
            guard let images else { missing.insert(ref.id); continue }
            tasks[ref.id] = Task { [weak self] in
                let outcome = await images.image(ref)
                var image: CGImage?
                if case .image(let data) = outcome {
                    image = await Task.detached(priority: .userInitiated) { Self.decode(data) }.value
                }
                guard let self else { return }
                self.tasks[ref.id] = nil
                if let image {
                    self.drawn[ref.id] = image
                } else if outcome != .cancelled {
                    self.missing.insert(ref.id)
                } else if !Task.isCancelled {
                    // The thread's images stopped this fetch (a new session, the thread's pieces let go) while the dock still
                    // wants it. Nothing else asks again until the picture's id changes, so without this it stays "Drawing…".
                    let tries = self.retries[ref.id, default: 0]
                    if tries < Self.maxRetries {
                        self.retries[ref.id] = tries + 1
                        self.load(prompt, from: images)
                    } else {
                        self.missing.insert(ref.id)
                    }
                }
            }
        }
    }

    /// Holds a picture already decoded (a preview's fixture), as if it had been fetched.
    public func hold(_ id: String, _ image: CGImage) {
        drawn[id] = image
    }

    public func cancel() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
