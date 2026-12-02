import AppKit
import SwiftUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A capture waiting in a thread's composer (CaptureDraft): one chip, its poster and "Capture 0:33".
/// What the agent reads (the `[capture …]` block, the contact sheet and the marked frames) joins
/// the message only when it is sent (`ComposerImageCapture.send`); the composer's words follow
/// the block as the note.
struct CaptureDraft: Identifiable, Equatable {
    let id = UUID()
    var folder: URL
    /// The block the agent reads, without a note: the composer's words become it.
    var block: String
    /// The contact sheet then the marked frames, prepared; the send takes what fits.
    var images: [NativeImage]
    var poster: CGImage?
    /// "0:33".
    var duration: String
    /// "2 marks, said “…the pay button sticks out of the card”".
    var detail: String

    static func == (a: CaptureDraft, b: CaptureDraft) -> Bool { a.id == b.id }

    init(_ result: CaptureResult) {
        folder = result.folder
        block = result.text(note: "")
        images = result.images
        poster = result.poster
        duration = CaptureSummary.clock(result.manifest.duration)
        detail = Self.detail(result.manifest)
    }

    /// The chip's second line: the marks, then the last words said.
    static func detail(_ manifest: CaptureManifest) -> String {
        var parts: [String] = []
        if let marks = CaptureMarks.summary(strokes: manifest.strokes.count, pins: manifest.pins.count) { parts.append(marks) }
        if let words = CaptureManifest.lastWords(manifest.sentences) { parts.append("said “\(words)”") }
        return parts.joined(separator: ", ")
    }
}

/// The composer's capture chip (CaptureDraft): the poster, "Capture" and its duration, what it holds,
/// and ×. Its poster opens the capture in the viewer.
struct CaptureDraftChip: View {
    let draft: CaptureDraft
    var open: () -> Void = {}
    let remove: () -> Void

    var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            Button(action: open) {
                Group {
                    if let poster = draft.poster {
                        Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        sh.bgSunken
                    }
                }
                .frame(width: AppLayout.captureDraftThumb.width, height: AppLayout.captureDraftThumb.height)
                .clipShape(RoundedRectangle(cornerRadius: SH.Radius.s))
                .shBorder(sh.lineSubtle, radius: SH.Radius.s)
                .overlay {
                    SHGlyph.capture.image
                        .font(.shSans(AppLayout.captureCardGlyph))
                        .foregroundStyle(sh.textPrimary)
                        .padding(SH.Space.xs)
                        .background(sh.bgRaised, in: Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play the capture")
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text("Capture").font(.sh(.ui)).foregroundStyle(sh.textPrimary)
                Text(draft.detail.isEmpty ? draft.duration : draft.duration + " · " + draft.detail)
                    .font(.sh(.caption))
                    .foregroundStyle(sh.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button(action: remove) { Image(systemName: "xmark") }
                .buttonStyle(.shIcon(size: SH.Height.controlS))
                .accessibilityLabel("Remove the capture")
                .help("Remove the capture from this message")
        }
        .padding(.leading, SH.Space.xs)
        .padding(.trailing, SH.Space.s)
        .padding(.vertical, SH.Space.xs)
        .background(sh.bgHover, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture, \(draft.duration)")
    }
}
