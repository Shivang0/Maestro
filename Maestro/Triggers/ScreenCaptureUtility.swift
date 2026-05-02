import AppKit
import ScreenCaptureKit

/// Lifted (with edits) from clicky's CompanionScreenCaptureUtility.
/// Captures every connected display as JPEG, labels which one has the cursor
/// ("primary focus"), excludes our own overlay windows.
struct MaestroScreenCapture {
    let imageData: Data
    let label: String
    let isCursorScreen: Bool
    let displayWidthInPoints: Int
    let displayHeightInPoints: Int
    let displayFrame: CGRect
    let screenshotWidthInPixels: Int
    let screenshotHeightInPixels: Int
}

@MainActor
enum ScreenCaptureUtility {
    /// Capture only the cursor screen by default. Multi-monitor users get
    /// just the focus screen — speeds up the vision call dramatically and
    /// matches what the user is actually looking at.
    /// Captures the cursor's screen at full quality, plus secondary screens
    /// at half-resolution so multi-monitor context is included without
    /// blowing up the vision payload. Single-monitor users get just one image.
    static func captureCursorScreenAsJPEG(maxDimension: Int = 1100, jpegQuality: CGFloat = 0.7) async throws -> [MaestroScreenCapture] {
        let displayCount = NSScreen.screens.count
        if displayCount <= 1 {
            return try await captureAllScreensAsJPEG(maxDimension: maxDimension, jpegQuality: jpegQuality, cursorOnly: true)
        }
        // Multi-monitor: cursor screen at full res, secondaries at 700px to keep payload manageable.
        let primary = try await captureAllScreensAsJPEG(maxDimension: maxDimension, jpegQuality: jpegQuality, cursorOnly: true)
        let secondary = try await captureAllScreensAsJPEG(maxDimension: 700, jpegQuality: 0.55, cursorOnly: false)
            .filter { !$0.isCursorScreen }
        return primary + secondary
    }

    static func captureAllScreensAsJPEG(maxDimension: Int = 1100, jpegQuality: CGFloat = 0.7, cursorOnly: Bool = true) async throws -> [MaestroScreenCapture] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw NSError(domain: "ScreenCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for capture"])
        }
        let mouseLocation = NSEvent.mouseLocation
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownAppWindows = content.windows.filter { $0.owningApplication?.bundleIdentifier == ownBundleIdentifier }

        var nsScreenByDisplayID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                nsScreenByDisplayID[id] = screen
            }
        }

        let sortedDisplays = content.displays.sorted { a, b in
            let frameA = nsScreenByDisplayID[a.displayID]?.frame ?? a.frame
            let frameB = nsScreenByDisplayID[b.displayID]?.frame ?? b.frame
            let aHas = frameA.contains(mouseLocation)
            let bHas = frameB.contains(mouseLocation)
            if aHas != bHas { return aHas }
            return false
        }

        var captures: [MaestroScreenCapture] = []
        let displaysToCapture = cursorOnly
            ? Array(sortedDisplays.prefix(1))
            : sortedDisplays
        for (idx, display) in displaysToCapture.enumerated() {
            let displayFrame = nsScreenByDisplayID[display.displayID]?.frame
                ?? CGRect(x: display.frame.origin.x, y: display.frame.origin.y,
                          width: CGFloat(display.width), height: CGFloat(display.height))
            let isCursorScreen = displayFrame.contains(mouseLocation)
            let filter = SCContentFilter(display: display, excludingWindows: ownAppWindows)
            let cfg = SCStreamConfiguration()
            let aspect = CGFloat(display.width) / CGFloat(display.height)
            if display.width >= display.height {
                cfg.width = maxDimension
                cfg.height = Int(CGFloat(maxDimension) / aspect)
            } else {
                cfg.height = maxDimension
                cfg.width = Int(CGFloat(maxDimension) * aspect)
            }
            cfg.showsCursor = true

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            guard let jpeg = NSBitmapImageRep(cgImage: cgImage)
                .representation(using: .jpeg, properties: [.compressionFactor: jpegQuality]) else { continue }

            let label: String
            if sortedDisplays.count == 1 {
                label = "user's screen (cursor is here)"
            } else if isCursorScreen {
                label = "screen \(idx + 1) of \(sortedDisplays.count) — cursor is here (primary focus)"
            } else {
                label = "screen \(idx + 1) of \(sortedDisplays.count) — secondary"
            }

            captures.append(MaestroScreenCapture(
                imageData: jpeg,
                label: label,
                isCursorScreen: isCursorScreen,
                displayWidthInPoints: Int(displayFrame.width),
                displayHeightInPoints: Int(displayFrame.height),
                displayFrame: displayFrame,
                screenshotWidthInPixels: cfg.width,
                screenshotHeightInPixels: cfg.height
            ))
        }
        guard !captures.isEmpty else {
            throw NSError(domain: "ScreenCapture", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to capture any screen"])
        }
        return captures
    }
}
