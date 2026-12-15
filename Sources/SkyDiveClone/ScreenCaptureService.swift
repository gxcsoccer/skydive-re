import Foundation
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

final class ScreenCaptureService {
    /// Cached shareable-content lookup. Enumerating `SCShareableContent` costs
    /// ~200 ms and was paid on *every* frame; the display and our own window
    /// set barely change during a task, so reuse them briefly. The filter is
    /// display-based, so windows opened by other apps are still captured.
    private struct CachedContext {
        let filter: SCContentFilter
        let displayFrame: CGRect
        let displayWidth: Int
        let displayHeight: Int
        let displayID: CGDirectDisplayID
        let cachedAt: Date
    }
    private var cachedContext: CachedContext?
    private static let cacheTTL: TimeInterval = 10

    static var isPreflightAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func saveJPEG(_ frame: CapturedFrame, to url: URL) throws {
        try frame.data.write(to: url, options: .atomic)
    }

    /// Captures the primary display, excluding this app's own visible windows.
    func capturePrimaryDisplay(maxWidth: Int, quality: Double) async throws -> CapturedFrame {
        debugLog("capture: preflight check")
        guard CGPreflightScreenCaptureAccess() else {
            throw SkydiveError.message(
                "Screen Recording permission is missing. Open System Settings → Privacy & Security → Screen & System Audio Recording and enable Skydive Clone."
            )
        }

        let mainID = CGMainDisplayID()
        let filter: SCContentFilter
        let displayFrame: CGRect
        let displayPixelWidth: Int
        let displayPixelHeight: Int
        let displayID: CGDirectDisplayID
        if let cached = cachedContext, cached.displayID == mainID,
           Date().timeIntervalSince(cached.cachedAt) < Self.cacheTTL {
            debugLog("capture: reusing cached SCShareableContent")
            filter = cached.filter
            displayFrame = cached.displayFrame
            displayPixelWidth = cached.displayWidth
            displayPixelHeight = cached.displayHeight
            displayID = cached.displayID
        } else {
            let content: SCShareableContent
            do {
                debugLog("capture: SCShareableContent start")
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                debugLog("capture: SCShareableContent done displays=\(content.displays.count) windows=\(content.windows.count)")
            } catch {
                throw SkydiveError.message(
                    "ScreenCaptureKit could not enumerate displays: \(error.localizedDescription). Check Screen Recording permission and restart the app."
                )
            }
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                throw SkydiveError.message("ScreenCaptureKit returned no displays.")
            }
            guard display.width > 0, display.height > 0 else {
                throw SkydiveError.message("The selected display reports zero size.")
            }
            let ownPID = getpid()
            let ownWindows = content.windows.filter { window in
                window.owningApplication?.processID == ownPID
            }
            filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            displayFrame = CGDisplayBounds(display.displayID)
            displayPixelWidth = display.width
            displayPixelHeight = display.height
            displayID = display.displayID
            cachedContext = CachedContext(
                filter: filter, displayFrame: displayFrame,
                displayWidth: displayPixelWidth, displayHeight: displayPixelHeight,
                displayID: displayID, cachedAt: Date()
            )
        }

        let width = min(maxWidth, displayPixelWidth)
        let height = max(1, Int((Double(displayPixelHeight) * Double(width) / Double(displayPixelWidth)).rounded()))
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true

        let image: CGImage
        do {
            debugLog("capture: SCScreenshotManager start target=\(width)x\(height)")
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            debugLog("capture: SCScreenshotManager done \(image.width)x\(image.height)")
        } catch {
            throw SkydiveError.message(
                "ScreenCaptureKit capture failed: \(error.localizedDescription). Enable Screen Recording for Skydive Clone and relaunch."
            )
        }

        guard let jpeg = ScreenCaptureService.jpegData(from: image, quality: quality) else {
            throw SkydiveError.message("Could not encode the screen capture as JPEG.")
        }

        return CapturedFrame(
            data: jpeg,
            imageWidth: image.width,
            imageHeight: image.height,
            displayFrame: displayFrame,
            displayID: displayID,
            capturedAt: Date()
        )
    }

    static func jpegData(from image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
