import SwiftUI
import ShepherdUI

/// Screen capture (CapturePermissions, CaptureStart, CaptureRecording, CaptureReview,
/// CaptureDestination, CaptureThread).
extension AppLayout {
    /// The permissions sheet: 460pt wide.
    static let capturePermissionsWidth: CGFloat = 460
    /// The capsule and its hint row, 8pt under the menu bar; 6pt between them.
    static let captureTopInset: CGFloat = SH.Space.m
    static let captureCapsuleHeight: CGFloat = 40
    static let captureHintHeight: CGFloat = 28
    /// The capsule's icon buttons.
    static let captureIconButton: CGFloat = 28
    /// The review panel: 540pt wide (CaptureReview).
    static let captureReviewWidth: CGFloat = 540
    /// The destination menu's list, at most this tall before it scrolls.
    static let captureDestinationListHeight: CGFloat = 300
    static let captureDestinationRowHeight: CGFloat = 44
    /// A frame's "#1" chip and its time label in the review.
    static let captureChipSize: CGFloat = 11.5
    /// The ink: a 5pt round line; a pin is a 26pt disc with its number at 14pt (CaptureRecording).
    static let captureInkWidth: CGFloat = 5
    static let capturePinDiameter: CGFloat = 26
    static let capturePinText: CGFloat = 14
    /// The contact sheet's chips, in points of a 1200-wide frame (`CaptureSheetChip`).
    static let captureSheetChipInset: CGFloat = 16
    static let captureSheetChipHeight: CGFloat = 40
    static let captureSheetChipText: CGFloat = 24
    /// The capture card in a thread (CaptureThread): the contact sheet at most 560 by 320pt.
    static let captureCardWidest: CGFloat = 560
    static let captureCardTallest: CGFloat = 320
    static let captureCardGlyph: CGFloat = 9
}

/// Screen capture's review grid and viewer (CaptureReview, CaptureViewer).
extension AppLayout {
    /// A key frame in the review's grid: three across, at most this tall.
    static let captureReviewThumbHeight: CGFloat = 104
    /// The review's frame lines scroll in this height once there are more than seven.
    static let captureReviewLinesHeight: CGFloat = 168
    static let captureReviewLinesUnscrolled = 7
    /// "#12 10:44" before a frame's line.
    static let captureLineLabelWidth: CGFloat = 64
    /// The viewer: most of the screen it opens on, never smaller than this.
    static let captureViewerMinimum = CGSize(width: 900, height: 560)
    static let captureViewerScreenShare: CGFloat = 0.86
    /// Its "Said and done" column.
    static let captureViewerSideWidth: CGFloat = 360
    /// Its bottom bar, the scrubber's track and knob, and a key frame's tick.
    static let captureViewerBarHeight: CGFloat = 56
    static let captureViewerTrack: CGFloat = 6
    static let captureViewerKnob: CGFloat = 16
    static let captureViewerTick: CGFloat = 14
    static let captureViewerTickWidth: CGFloat = 2
    /// The viewer's play button.
    static let captureViewerPlay: CGFloat = 32
}
