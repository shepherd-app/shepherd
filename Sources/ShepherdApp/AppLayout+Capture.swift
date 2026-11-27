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
    /// The review panel: 540pt wide (CaptureReview), its frame at most 300pt tall.
    static let captureReviewWidth: CGFloat = 540
    static let captureReviewFrameHeight: CGFloat = 300
    /// The destination menu's list, at most this tall before it scrolls.
    static let captureDestinationListHeight: CGFloat = 300
    static let captureDestinationRowHeight: CGFloat = 44
    /// The frame's "#1" chip and its time label in the review.
    static let captureChipSize: CGFloat = 11.5
    /// The ink: a 5pt round line; a pin is a 26pt disc with its number at 14pt (CaptureRecording).
    static let captureInkWidth: CGFloat = 5
    static let capturePinDiameter: CGFloat = 26
    static let capturePinText: CGFloat = 14
    /// The contact sheet's "#1" chip, in points of a 1200-wide frame (`CaptureSheetChip`).
    static let captureSheetChipInset: CGFloat = 16
    static let captureSheetChipWidth: CGFloat = 64
    static let captureSheetChipHeight: CGFloat = 40
    static let captureSheetChipText: CGFloat = 24
    /// The capture card in a thread (CaptureThread): the contact sheet at most 560 by 320pt.
    static let captureCardWidest: CGFloat = 560
    static let captureCardTallest: CGFloat = 320
    static let captureCardGlyph: CGFloat = 9
}
