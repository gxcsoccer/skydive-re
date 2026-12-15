import Foundation
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

final class ScreenCaptureService {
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

        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw SkydiveError.message("ScreenCaptureKit returned no displays.")
        }
        let displayFrame = CGDisplayBounds(display.displayID)
        guard display.width > 0, display.height > 0 else {
            throw SkydiveError.message("The selected display reports zero size.")
        }

        let ownPID = getpid()
        let ownWindows = content.windows.filter { window in
            window.owningApplication?.processID == ownPID
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        let width = min(maxWidth, display.width)
        let height = max(1, Int((Double(display.height) * Double(width) / Double(display.width)).rounded()))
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
            debugLog("capture: SCScreenshotManager start ownWindows=\(ownWindows.count) target=\(width)x\(height)")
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
            displayID: display.displayID,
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
