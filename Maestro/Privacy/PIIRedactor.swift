import Foundation
import CoreGraphics
import Vision
import ImageIO
import CoreImage

/// Redacts personally identifiable information (PII) from screenshots before
/// they leave the device. Runs Apple's Vision OCR over the image, matches a
/// handful of regexes against each recognized text observation, and paints
/// opaque black rectangles over any matches.
///
/// Failures (Vision unavailable, no text, regex misses) silently fall through
/// to returning the original CGImage — redaction must never block a capture.
enum PIIRedactor {

    // MARK: - Public API

    /// Runs OCR on `cgImage`, redacts any matched PII, and returns the result.
    /// Always returns a usable image: if Vision fails or no PII is found, the
    /// original is returned unchanged.
    static func redact(_ cgImage: CGImage) async -> CGImage {
        // Vision is fine off-main; hop to a background task explicitly so we
        // don't accidentally hold up the @MainActor caller.
        return await Task.detached(priority: .userInitiated) { () -> CGImage in
            let observations = await runOCR(on: cgImage)
            guard !observations.isEmpty else { return cgImage }

            let boxes = piiBoundingBoxes(in: observations, imageSize: CGSize(width: cgImage.width, height: cgImage.height))
            guard !boxes.isEmpty else { return cgImage }

            return drawBlackRects(boxes, over: cgImage) ?? cgImage
        }.value
    }

    // MARK: - OCR

    private static func runOCR(on cgImage: CGImage) async -> [VNRecognizedTextObservation] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[VNRecognizedTextObservation], Never>) in
            let request = VNRecognizeTextRequest { request, error in
                if let _ = error {
                    continuation.resume(returning: [])
                    return
                }
                let results = (request.results as? [VNRecognizedTextObservation]) ?? []
                continuation.resume(returning: results)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(returning: [])
            }
        }
    }

    // MARK: - Regex matching

    /// Compiled once. Each regex carries a label only for documentation; we
    /// don't currently differentiate redaction styles by type.
    private static let patterns: [NSRegularExpression] = {
        let raw: [(String, NSRegularExpression.Options)] = [
            // Email
            (#"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, [.caseInsensitive]),
            // Phone
            (#"\+?\d{1,3}[\s.-]?\(?\d{2,4}\)?[\s.-]?\d{3,4}[\s.-]?\d{3,4}"#, []),
            // Credit card
            (#"\b\d{4}[\s-]?\d{4}[\s-]?\d{4}[\s-]?\d{4}\b"#, []),
            // SSN
            (#"\b\d{3}-\d{2}-\d{4}\b"#, []),
            // Postal address
            (#"\b\d{1,5}\s+[A-Z][a-zA-Z]+(\s+[A-Z][a-zA-Z]+)*\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Lane|Ln|Drive|Dr)\b"#, []),
        ]
        return raw.compactMap { try? NSRegularExpression(pattern: $0.0, options: $0.1) }
    }()

    /// Returns the set of pixel-space rectangles to paint black.
    private static func piiBoundingBoxes(
        in observations: [VNRecognizedTextObservation],
        imageSize: CGSize
    ) -> [CGRect] {
        var boxes: [CGRect] = []
        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let text = candidate.string
            if !containsPII(text) { continue }
            // Vision returns bounding boxes in normalized coords with origin
            // bottom-left. We need pixel coords with origin top-left for the
            // CoreGraphics fill below.
            boxes.append(pixelRect(from: obs.boundingBox, imageSize: imageSize))
        }
        return boxes
    }

    private static func containsPII(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for regex in patterns {
            if regex.firstMatch(in: text, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Geometry

    /// Convert a Vision normalized bounding box (origin bottom-left) into a
    /// pixel-space CGRect with origin top-left, matching the coordinate space
    /// used by CGContext when drawing into a bitmap.
    private static func pixelRect(from normalized: CGRect, imageSize: CGSize) -> CGRect {
        let x = normalized.origin.x * imageSize.width
        let w = normalized.size.width * imageSize.width
        let h = normalized.size.height * imageSize.height
        // Flip Y: Vision's y is the bottom of the box from the bottom edge;
        // CG bitmap top-left wants y measured from the top.
        let y = (1.0 - normalized.origin.y - normalized.size.height) * imageSize.height
        // Pad slightly so we cover descenders/anti-aliased edges.
        let pad: CGFloat = 2.0
        return CGRect(x: x - pad, y: y - pad, width: w + pad * 2, height: h + pad * 2)
            .integral
    }

    // MARK: - Drawing

    private static func drawBlackRects(_ rects: [CGRect], over cgImage: CGImage) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Draw original image. CGContext is bottom-left origin, so we draw
        // into the full bounds and then flip the redaction rects' y coords
        // back to bottom-left for the fill step.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(cgImage, in: bounds)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in rects {
            // Flip y: rects were computed in top-left space; CGContext is
            // bottom-left.
            let flipped = CGRect(
                x: rect.origin.x,
                y: CGFloat(height) - rect.origin.y - rect.size.height,
                width: rect.size.width,
                height: rect.size.height
            )
            context.fill(flipped)
        }
        return context.makeImage()
    }
}
