import SwiftUI
import UIKit
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdViews

// A screen capture sent from the Mac (MobileCapture), as the person sees it: a video card, its
// poster with ▶ and "Capture 0:33", the note under it. The contact sheet and frames the message
// carries are the agent's and never drawn. The phone doesn't record, and the video stays on the
// Mac that recorded it: tapping shows the poster large and says so.

extension MobileLayout {
    /// The card's small triangle before "Capture", and the ▶ disc over the poster.
    static let captureGlyph: CGFloat = 10
    static let capturePlay: CGFloat = 44
    static let capturePlayGlyph: CGFloat = 16
    /// The poster is decoded no larger than this many pixels on its long side.
    static let capturePosterPixels = 1600
}

// The capture card reads `threadImages` (declared in ThreadImages.swift) for its poster.

/// The head of a capture's bubble: the poster with ▶, then its label.
struct CaptureCardHead: View {
    let capture: NativeCaptureCard
    let refs: [NativeImageRef]
    @Environment(\.threadImages) private var images
    @State private var poster: UIImage?
    @State private var showing = false

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Button { showing = true } label: {
                ZStack {
                    if let poster {
                        Image(uiImage: poster).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Rectangle().fill(sh.bgSunken).aspectRatio(16.0 / 10.0, contentMode: .fit)
                    }
                    SHGlyph.capture.image
                        .font(.shSans(MobileLayout.capturePlayGlyph))
                        .foregroundStyle(sh.textPrimary)
                        .frame(width: MobileLayout.capturePlay, height: MobileLayout.capturePlay)
                        .background(sh.bgRaised, in: Circle())
                        .shPopover(radius: MobileLayout.capturePlay / 2)
                }
                .aspectRatio(poster.map { $0.size.width / max(1, $0.size.height) } ?? 16.0 / 10.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
                .shBorder(sh.lineSubtle, radius: SH.Radius.l)
            }
            .buttonStyle(.plain)
            .disabled(poster == nil)
            .accessibilityLabel("Capture poster")
            .accessibilityHint("Shows it large. The video plays on the Mac that recorded it.")
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                SHGlyph.capture.image
                    .font(.shSans(MobileLayout.captureGlyph))
                    .foregroundStyle(sh.textSecondary)
                    .accessibilityHidden(true)
                Text("Capture").font(.sh(.headline)).foregroundStyle(sh.textPrimary)
                Text(capture.duration).font(.sh(.ui)).monospacedDigit().foregroundStyle(sh.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Screen capture, \(capture.duration)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: refs.first?.id) {
            guard poster == nil, let pick = CapturePoster.source(images: refs.count), pick.index < refs.count, let images,
                  case .image(let data) = await images.image(refs[pick.index]) else { return }
            let frames = capture.frames
            let decoded = await Task.detached(priority: .userInitiated) {
                CapturePoster.image(data, cut: pick.cut, frames: frames, longest: MobileLayout.capturePosterPixels)
            }.value
            if !Task.isCancelled, let decoded { poster = UIImage(cgImage: decoded) }
        }
        .fullScreenCover(isPresented: $showing) {
            CapturePosterView(poster: poster, duration: capture.duration) { showing = false }
        }
    }
}

/// The poster large, on its own: the phone can't play the video, which is on the recording Mac.
struct CapturePosterView: View {
    let poster: UIImage?
    let duration: String
    let close: () -> Void

    var body: some View {
        let sh = Color.sh
        VStack(spacing: SH.Space.l) {
            HStack {
                Text("Capture").font(.sh(.headline)).foregroundStyle(sh.textPrimary)
                Text(duration).font(.sh(.ui)).monospacedDigit().foregroundStyle(sh.textSecondary)
                Spacer()
                Button("Done", action: close).font(.sh(.ui)).frame(minHeight: SH.Height.touch)
            }
            Spacer(minLength: 0)
            if let poster {
                Image(uiImage: poster).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
                    .accessibilityLabel("Capture poster")
            }
            Text("The video plays on the Mac that recorded it.")
                .font(.sh(.caption))
                .foregroundStyle(sh.textTertiary)
            Spacer(minLength: 0)
        }
        .padding(SH.Space.xl)
        .background(sh.bgWindow)
    }
}
