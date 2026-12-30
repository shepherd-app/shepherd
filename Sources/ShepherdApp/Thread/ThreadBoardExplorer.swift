import DesignSurfaceKit
import ShepherdCore
import ShepherdProtocol
import ShepherdUI
import SwiftUI

/// A host-authorized copy, including only the dependencies granted to this copy.
/// The host must resolve these together at capture time (including a proposal's own
/// source). A reference picture folder or the current design is never a file source.
struct ThreadBoardSnapshot: Sendable {
    let payload: DesignReferencePayload
    let files: DesignExportFiles
    /// Set only by the authorized reader after checking this exact bundle against the
    /// authoritative pinned copy, including proposal bytes, imports, members, support,
    /// assets, index and renderSHA where applicable. Never derive this from boardSHA alone
    /// or accept a verification flag from the wire.
    let verifiedFiles: Bool

    typealias Reader = @MainActor (AgentID, UUID) async -> ThreadBoardSnapshot?

    struct Pin: Hashable, Sendable {
        let agent: AgentID
        let copy: UUID
        let reference: DesignReference
    }

    func validatedSize(for pin: Pin) -> CGSize? {
        guard verifiedFiles, payload.agentID == pin.agent, payload.id == pin.copy,
              payload.reference == pin.reference, pin.reference.revision == payload.revision,
              pin.reference.kind == .board, let path = pin.reference.board,
              files.boards == [path], files.members.contains(path), let source = files.sources[path],
              let file = payload.source, file.name == DesignReferenceFileNames.source(pin.reference),
              file.bytes > 0, file.bytes <= 16 * 1024 * 1024, source.utf8.count == file.bytes,
              let width = payload.width, let height = payload.height,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        // Drafts and changes have no boardSHA. baseSHA describes the board they replace.
        if let sha = payload.boardSHA {
            guard FleetSyncProtocol.hash(Data(source.utf8)) == sha else { return nil }
        } else if payload.proposal == nil {
            return nil
        }
        return CGSize(width: width, height: height)
    }
}

extension EnvironmentValues {
    /// Whether a mounted thread is on screen. Hidden threads draw no live boards.
    @Entry var threadBoardExplorerActive = true
}

extension DesignReferenceChips.Board {
    /// Whether the board can draw live: a pinned board copy with a reader for its files.
    /// Stale boards stay explorable: the explorer draws the pinned revision, never the live one.
    /// Drafts and changes are explorable while the host keeps their source.
    func isExplorable(with read: ThreadBoardSnapshot.Reader?) -> Bool {
        copy != nil && reference.kind == .board && reference.revision != nil && read != nil
    }
}

/// Give the explorer a bounded frame. Set active to false while a mounted thread is hidden.
/// The ordinary referenceKept response carries only a picture, so reading is opt-in.
struct ThreadBoardExplorer: View {
    enum Placement { case inline, pane, fullscreen }

    let board: DesignReferenceChips.Board
    let placement: Placement
    let active: Bool
    var read: ThreadBoardSnapshot.Reader? = nil
    @Environment(\.mainWindowVisible) private var visible
    @Environment(\.designReferences) private var references

    var body: some View {
        if active, visible, let references, let copy = board.copy, board.reference.kind == .board,
           board.reference.revision != nil, let read {
            let pin = ThreadBoardSnapshot.Pin(agent: references.agentID, copy: copy, reference: board.reference)
            Session(board: board, pin: pin, read: read, inline: placement == .inline)
                .id(pin)
                .id(ObjectIdentifier(references))
        } else {
            Picture(board: board, status: "Picture only")
        }
    }

    private struct Picture: View {
        let board: DesignReferenceChips.Board
        let status: String

        var body: some View {
            VStack(spacing: SH.Space.m) {
                if let picture = board.picture {
                    picture.image.resizable().scaledToFit().accessibilityLabel(board.board)
                }
                Text(board.picture == nil ? "Board unavailable" : status)
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
    }

    private struct Session: View {
        let board: DesignReferenceChips.Board
        let pin: ThreadBoardSnapshot.Pin
        let read: ThreadBoardSnapshot.Reader
        let inline: Bool
        @State private var exploring = false

        var body: some View {
            if inline && !exploring {
                VStack(spacing: SH.Space.m) {
                    board.picture?.image.resizable().scaledToFit().accessibilityLabel(board.board)
                    Button("Explore") { exploring = true }.buttonStyle(.shBoardLink())
                        .help("Explore the board as the agent saw it")
                }
            } else {
                Stage(board: board, pin: pin, read: read, done: inline ? { exploring = false } : nil)
            }
        }
    }

    private struct Stage: View {
        let board: DesignReferenceChips.Board
        let pin: ThreadBoardSnapshot.Pin
        let read: ThreadBoardSnapshot.Reader
        let done: (() -> Void)?
        @State private var session = ThreadBoardSession()
        @State private var retry = 0
        @State private var zoom = SHPictureZoom.fit
        @State private var pan = CGSize.zero
        @State private var panning = false
        @GestureState private var drag = CGSize.zero

        var body: some View {
            VStack(spacing: SH.Space.m) {
                if let view = session.view {
                    GeometryReader { geometry in
                        let room = geometry.size
                        let scale = zoom.scale(natural: view.boardSize, room: room)
                        let offset = ThreadBoardSession.offset(pan, drag: drag, size: view.boardSize, scale: scale, room: room)
                        BoardHost(view: view, room: room, scale: scale, offset: offset)
                            .allowsHitTesting(!panning)
                            .overlay {
                                if panning {
                                    Color.clear.contentShape(Rectangle())
                                        .gesture(DragGesture().updating($drag) { value, state, _ in
                                            state = value.translation
                                        }.onEnded { value in
                                            pan = ThreadBoardSession.offset(pan, drag: value.translation, size: view.boardSize,
                                                                            scale: scale, room: room)
                                        })
                                }
                            }
                            .onChange(of: room) { _, _ in pan = offset }
                            .onChange(of: zoom) { _, _ in pan = offset }
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
                    }
                } else {
                    Picture(board: board, status: session.failed ? "Picture only" : "Loading board…")
                }
                HStack(spacing: SH.Space.m) {
                    if let view = session.view {
                        Button("−") { step(false, size: view.boardSize) }.accessibilityLabel("Zoom out").help("Zoom out")
                        Button("Fit") { zoom = .fit; pan = .zero; panning = false }.help("Fit the board")
                        Button("100%") { zoom = .actual }.help("Show at full size")
                        Button("+") { step(true, size: view.boardSize) }.accessibilityLabel("Zoom in").help("Zoom in")
                        Button(panning ? "Interact" : "Pan") { panning.toggle() }
                            .help(panning ? "Interact with the board" : "Drag to pan")
                    }
                    if session.failed { Button("Retry") { retry += 1 }.help("Try loading the board again") }
                    if let done { Button("Done", action: done).help("Back to the picture") }
                }
                .buttonStyle(.shBoardLink())
            }
            .clipped()
            .task(id: retry) { await session.load(pin, read: read) }
            .onDisappear { session.stop() }
        }

        @State private var viewport = CGSize.zero

        private func step(_ closer: Bool, size: CGSize) {
            zoom = zoom.stepped(closer: closer, natural: size, room: viewport)
        }
    }

    /// Keep WebKit's intrinsic document dimensions out of the thread's layout.
    private struct BoardHost: NSViewRepresentable {
        let view: DesignBoardView
        let room: CGSize
        let scale: CGFloat
        let offset: CGSize

        func makeNSView(context: Context) -> NSView {
            let host = NSView()
            host.clipsToBounds = true
            host.addSubview(view)
            return host
        }

        static func dismantleNSView(_ host: NSView, coordinator: ()) {
            host.subviews.forEach { $0.removeFromSuperview() }
        }

        func updateNSView(_ host: NSView, context: Context) {
            view.zoom = scale
            view.setFrameOrigin(CGPoint(x: room.width / 2 - view.frame.width / 2 + offset.width,
                                        y: room.height / 2 - view.frame.height / 2 - offset.height))
        }
    }
}

@Observable @MainActor
final class ThreadBoardSession {
    private(set) var view: DesignBoardView?
    private(set) var failed = false
    private var attempt: UUID?
    @ObservationIgnored private var pending: Task<ThreadBoardSnapshot?, Never>?
    private static let live = NSHashTable<DesignBoardView>.weakObjects()

    func load(_ pin: ThreadBoardSnapshot.Pin, timeout: Duration = .seconds(15),
              read: @escaping ThreadBoardSnapshot.Reader) async {
        stop()
        let token = UUID()
        attempt = token
        failed = false
        // A transport can ignore cancellation. Bound the wait independently, then
        // cancel the read and invalidate its token on timeout, retry or disappearance.
        let request = Task { @MainActor in await read(pin.agent, pin.copy) }
        pending = request
        let result = await DesignReferenceChips.within(timeout) { await request.value }
        guard attempt == token else { return }
        pending = nil
        request.cancel()
        guard let snapshot = result ?? nil, !Task.isCancelled,
              let path = pin.reference.board,
              let size = await Task.detached(priority: .userInitiated, operation: {
                  snapshot.validatedSize(for: pin)
              }).value, attempt == token, !Task.isCancelled, Self.hasCapacity(Self.live.allObjects.count) else {
            fail(token)
            return
        }
        let surface = DesignSurface(designID: pin.reference.designID, source: snapshot.files, network: .none)
        let board = DesignBoardView(surface: surface, board: path, size: size)
        Self.live.add(board)
        board.onEvent = { [weak self] event in
            if Self.endsSession(event) { self?.fail(token) }
        }
        do {
            _ = try await board.load(timeout: .seconds(15))
            guard attempt == token, !Task.isCancelled else { return }
            view = board
        } catch {
            fail(token)
        }
    }

    static func hasCapacity(_ count: Int) -> Bool { count < 5 }

    static func endsSession(_ event: DesignBoardEvent) -> Bool {
        switch event {
        case .terminated: true
        // A runtime problem can leave a useful, interactive board. load() throws on boot failure.
        case .problem, .booted, .resized, .link: false
        }
    }

    private func fail(_ token: UUID) {
        guard attempt == token else { return }
        stop()
        failed = true
    }

    func stop() {
        attempt = nil
        pending?.cancel()
        pending = nil
        view?.onEvent = nil
        view = nil
    }

    static func offset(_ pan: CGSize, drag: CGSize, size: CGSize, scale: CGFloat, room: CGSize) -> CGSize {
        func clamp(_ value: CGFloat, _ dimension: CGFloat, _ available: CGFloat) -> CGFloat {
            let extent = max(0, (dimension * scale - available) / 2)
            return min(extent, max(-extent, value))
        }
        return CGSize(width: clamp(pan.width + drag.width, size.width, room.width),
                      height: clamp(pan.height + drag.height, size.height, room.height))
    }
}
