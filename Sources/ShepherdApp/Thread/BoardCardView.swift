import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A board the agent showed with design_show, or wrote into the design with board_write or board_edit (ThreadBoardShown,
/// ThreadBoardStale, ThreadBoardEdited): the copy it
/// was sent, drawn as a card that keeps what the agent saw after the design moves on. A board it
/// drew (ThreadBoardDraft, ThreadBoardChange) comes under its "Drew a board" line, with Discard
/// and Add to design (or Apply to design) while it waits. Where the thread can't read its
/// references (the Design tool off), or until the copy is read, the call stays its activity line.
struct BoardCardView<Fallback: View>: View {
    let id: UUID
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.designReferences) private var references
    @Environment(\.threadBoardExplorerActive) private var explorerActive
    @State private var failure: String?

    var body: some View {
        if let references, let board = references.boards[id] {
            VStack(alignment: .leading, spacing: AppLayout.activitySpacing) {
                if let label = board.lineLabel {
                    SHActivityLine(kind: .drew, label: label, meta: board.lineMeta ?? "", status: .done)
                }
                let read: ThreadBoardSnapshot.Reader = { agent, copy in
                    await references.readBoardSnapshot(agentID: agent, copyID: copy)
                }
                SHBoardCard(design: board.design, board: board.board, meta: board.footerMeta ?? board.meta, note: failure ?? board.note,
                            size: board.size, picture: board.picture.map { .picture($0.image) } ?? (board.hasPicture ? .loading : .missing),
                            open: { references.io.fullScreen(board) }, title: board.title,
                            header: board.header.map { SHBoardCardHeader(label: $0.label, tag: $0.tag) },
                            before: board.comparison(in: references),
                            explorer: board.isExplorable(with: read)
                                ? AnyView(ThreadBoardExplorer(board: board, placement: .inline,
                                                              active: explorerActive, read: read))
                                : nil) {
                    Button("Open beside") { references.io.showBeside(board) }.buttonStyle(.shBoardLink(quiet: true))
                    Button { references.io.fullScreen(board) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.shIcon).help("Full screen").accessibilityLabel("Full screen")
                    BoardActions(board: board, busy: references.settling.contains(id), settle: settle, open: { references.io.open($0) })
                }
            }
            .task(id: references.generation) { await references.loadBoard(id) }
        } else {
            fallback()
                .task(id: references?.generation) { await references?.loadBoard(id) }
        }
    }

    private func settle(_ accept: Bool) {
        guard let references else { return }
        Task { failure = await references.settle(id, accept: accept) }
    }
}

extension DesignReferenceChips.Board {
    @MainActor func comparison(in references: DesignReferenceChips?) -> SHBoardBefore? {
        guard proposal?.kind == .change, let revision = reference.revision else { return nil }
        return SHBoardBefore(revision: revision, picture: references?.original(for: self)?.image)
    }
}

/// A board's actions, on its card and under the pane, as links (GXBoardShown): a drawn board's
/// Discard and Add (or Apply) to design while it waits; a shown one's way to the board as it is
/// now once the design moved on, and Open in design.
struct BoardActions: View {
    let board: DesignReferenceChips.Board
    var busy = false
    var settle: ((Bool) -> Void)?
    var open: ((DesignReference) -> Void)?

    var body: some View {
        if let proposal = board.proposal {
            if proposal.state == .pending, let settle {
                Button("Discard") { settle(false) }
                    .buttonStyle(.shBoardLink(quiet: true))
                    .disabled(busy)
                Button(proposal.kind == .draft ? "Add to design" : "Apply to design") { settle(true) }
                    .buttonStyle(.shBoardLink())
                    .disabled(busy)
            }
        }
        if let target = board.designTarget, let open {
            Button(board.showLatest == nil ? "Open in design" : "Open the board as it is now") { open(target) }
                .buttonStyle(.shBoardLink())
                .help(board.showLatest == nil ? "Open in design" : "Open the board as it is now")
        }
    }
}

/// The board a card opened beside the thread (ThreadBoardPane), in the side pane's Design tab; a
/// board the agent drew keeps Discard and Apply under it.
struct BoardPane: View {
    let board: DesignReferenceChips.Board
    var references: DesignReferenceChips? = nil
    let open: () -> Void
    var expand: (() -> Void)?
    /// The pane covers the window (fullscreen): the explorer takes the whole canvas.
    var fullscreen = false
    /// The layout is on screen. Hidden layouts draw no live boards.
    var active = true
    @State private var fullPicture: SHReferenceImage?
    var settle: ((Bool) -> Void)?

    private var shown: DesignReferenceChips.Board {
        var shown = board
        if let fullPicture { shown.picture = fullPicture }
        return shown
    }

    private var read: ThreadBoardSnapshot.Reader? {
        guard let references else { return nil }
        return { agent, copy in await references.readBoardSnapshot(agentID: agent, copyID: copy) }
    }

    var body: some View {
        let pending = board.proposal?.state == .pending && settle != nil
        SHBoardPane(design: board.design, board: board.board, meta: board.meta, size: board.size,
                    picture: (fullPicture ?? board.picture)?.image, open: board.designTarget == nil ? nil : open,
                    expand: expand, before: board.comparison(in: references),
                    explorer: board.isExplorable(with: read)
                        ? AnyView(ThreadBoardExplorer(board: shown, placement: fullscreen ? .fullscreen : .pane,
                                                      active: active, read: read)
                            .environment(\.designReferences, references))
                        : nil,
                    footer: pending) {
            if pending, let settle {
                BoardActions(board: board, busy: board.copy.map { references?.settling.contains($0) == true } ?? false, settle: settle)
            }
        }
        .task(id: board.pictureURL) {
            guard let url = board.pictureURL, let size = board.size else { return }
            let picture = await DesignReferenceChips.picture(url, id: url.absoluteString, maxPixels: max(size.width, size.height) * 2)
            if !Task.isCancelled { fullPicture = picture }
        }
        .task(id: references?.generation) {
            if let copy = board.copy { await references?.loadBoard(copy) }
        }
    }
}
