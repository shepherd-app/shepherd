import CryptoKit
import Foundation
import ImageIO
import ShepherdProtocol
import UniformTypeIdentifiers

/// What the lead's composer may attach. The same bounds as a thread's send (`NativeImage`), checked on
/// the bytes themselves, since a viewer's claim of a type or a size proves nothing. The bytes live only in
/// the owner's memory until the lead's turn ends: never in the team's state, the transcript, a receipt or a log.
enum OrchestratorImages {
    /// Everything a team may hold undelivered or in flight, and all teams together. A restart discards both
    /// (a turn is never replayed), so this is memory, not disk.
    static let maxBytesPerTeam = 2 * NativeImage.maxBytesPerSend
    static let maxBytesOutstanding = 3 * NativeImage.maxBytesPerSend

    /// Throws unless every image is a raster type the thread offers whose own bytes are that type, within
    /// the per-image, per-send and pixel bounds.
    static func validate(_ images: [NativeImage]) throws {
        guard images.count <= NativeImage.maxPerSend, NativeImage.fitOneSend(images) else {
            throw OrchestrationError("Send up to \(NativeImage.maxPerSend) images of \(NativeImage.maxBytes / 1024 / 1024) MiB each, \(NativeImage.maxBytesPerSend / 1024 / 1024) MiB together.")
        }
        for image in images {
            guard NativeImage.threadMimeTypes.contains(image.mimeType), (1...NativeImage.maxBytes).contains(image.data.count),
                  isRaster(image.data, as: image.mimeType) else {
                throw OrchestrationError("Attach PNG, JPEG, GIF or WebP images that fit the size limits.")
            }
        }
    }

    private static func isRaster(_ data: Data, as mimeType: String) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let kind = CGImageSourceGetType(source) as String?, UTType(kind)?.preferredMIMEType == mimeType,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        return NativeImage.fitsPixelBound(width: width, height: height)
    }

    /// The plain line a transcript keeps in place of the pictures.
    static func note(_ count: Int) -> String { count == 1 ? "1 image attached" : "\(count) images attached" }

    /// What an operation's receipt compares: hashes, never bytes or file names.
    struct Digest: Codable {
        let mimeType: String
        let sha256: String
    }

    static func digests(_ images: [NativeImage]) -> [Digest] {
        images.map { .init(mimeType: $0.mimeType, sha256: SHA256.hash(data: $0.data).map { String(format: "%02x", $0) }.joined()) }
    }
}
