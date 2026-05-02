import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Writes small JPEG thumbnails of redacted screenshots into the audit folder
/// so the user can later inspect what was actually sent to Anthropic for any
/// given prompt.
enum AuditThumbnail {

    /// Save a 256px-max scaled JPEG of `jpegData` to
    /// `~/CanonBrain/.audit/thumbs/<prompt>.jpg`. Best-effort: any IO or
    /// decode failure is swallowed — auditing must never break the prompt
    /// pipeline.
    static func writeThumbnail(_ jpegData: Data, for prompt: UUID) {
        let thumbsDir = CanonBrain.audit.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)

        guard let scaled = scaledJPEG(from: jpegData, maxDimension: 256) else { return }
        let dest = thumbsDir.appendingPathComponent("\(prompt.uuidString).jpg")
        try? scaled.write(to: dest, options: .atomic)
    }

    // MARK: - Scaling

    /// Decode `jpegData`, scale longest edge to `maxDimension`, re-encode as
    /// JPEG. Returns nil if any step fails.
    private static func scaledJPEG(from jpegData: Data, maxDimension: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6])
    }
}
