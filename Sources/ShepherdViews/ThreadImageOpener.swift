import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

extension EnvironmentValues {
    /// The thread's images, for the views that draw them; nil where there is none (a transcript of a subagent, a preview).
    @Entry public var threadImages: NativeThreadImages? = nil
    /// Opens the viewer on `ViewerImage`s, the first being the one pressed.
    @Entry public var viewImages: ThreadImageOpener = ThreadImageOpener { _, _ in }
}

/// A closure the environment can compare by what it captured (the thread's store, and whether the
/// host serves images), so a thread redraw per streamed chunk does not rebuild every thumbnail.
public struct ThreadImageOpener: Equatable {
    private let store: ObjectIdentifier?
    private let hasImages: Bool
    public let run: (ThreadImageSet, Int) -> Void
    public init(store: AnyObject? = nil, hasImages: Bool = false, _ run: @escaping (ThreadImageSet, Int) -> Void) {
        self.store = store.map(ObjectIdentifier.init)
        self.hasImages = hasImages
        self.run = run
    }
    public func callAsFunction(_ set: ThreadImageSet, _ index: Int) { run(set, index) }
    public static func == (a: ThreadImageOpener, b: ThreadImageOpener) -> Bool { a.store == b.store && a.hasImages == b.hasImages }
}

/// The images of one message, in the order they are shown.
public struct ThreadImageSet: Equatable {
    public var refs: [NativeImageRef]
    public var names: [String]
    public var origin: String

    public init(refs: [NativeImageRef], names: [String], origin: String) {
        self.refs = refs
        self.names = names
        self.origin = origin
    }
}
