import Foundation
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import CoreImage

/// Receives frames from a running `SCStream` and keeps the newest one as a
/// `CGImage`, so a capture request can be served from the ring buffer
/// instead of paying for a one-shot screenshot each time.
private final class CaptureStreamOutput: NSObject, SCStreamOutput {
    var onImage: ((CGImage) -> Void)?
    private let ciContext = CIContext()

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        onImage?(cgImage)
    }
}

final class ScreenCaptureService: NSObject, SCStreamDelegate {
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

    // MARK: - Streaming capture (ring buffer)

    /// One-shot `SCScreenshotManager` captures cost ~80 ms each even with a
    /// cached filter. A running `SCStream` keeps the latest frame ready, so
    /// serving a capture costs only "wait for the next fresh frame + JPEG
    /// encode". Disable with `SKYDIVE_STREAM_CAPTURE=0`.
    private let streamEnabled = ProcessInfo.processInfo.environment["SKYDIVE_STREAM_CAPTURE"] != "0"
    private var stream: SCStream?
    private var streamOutput: CaptureStreamOutput?
    private var streamSize: (width: Int, height: Int)?
    /// Display the running stream's filter is bound to. A stream must never
    /// be reused for a different display (e.g. after the main display
    /// changes), even when both displays have the same pixel size.
    private var streamDisplayID: CGDirectDisplayID?
    /// Set when the stream reports a terminal error. A failed stream must
    /// never serve its last cached frame as if it were current.
    private var streamFailed = false
    private let streamLock = NSLock()
    private var latestStreamImage: CGImage?
    private var latestStreamImageAt = Date.distantPast
    private var lastStreamCaptureAt = Date.distantPast
    private var idleStopItem: DispatchWorkItem?
    /// Continuous-capture telemetry: frames received from SCStream, frames
    /// actually served to callers, and how many carried new pixels.
    private(set) var streamFramesReceived = 0
    private(set) var streamFramesServed = 0
    private(set) var streamFramesChanged = 0
    private var lastServedFrameHash: Int = 0

    func streamStats() -> (received: Int, served: Int, changed: Int) {
        streamLock.lock()
        defer { streamLock.unlock() }
        return (streamFramesReceived, streamFramesServed, streamFramesChanged)
    }

    /// Cheap sampled hash of a frame's pixels, for change detection.
    /// Draws the frame into a 32×32 bitmap (4 KB) and hashes that, instead of
    /// materializing the image's whole data provider (~5 MB) to sample it.
    static func frameHash(_ image: CGImage) -> Int {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        // Full scan of the 4 KB thumbnail: sparse sampling (every 64th
        // byte = only red channels) missed small/localized changes.
        var hash = pixels.count
        for byte in pixels {
            hash = hash &* 31 &+ Int(byte)
        }
        return hash
    }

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
    func capturePrimaryDisplay(maxWidth: Int, quality: Double, forceOneShot: Bool = false) async throws -> CapturedFrame {
        debugLog("capture: preflight check")
        guard CGPreflightScreenCaptureAccess() else {
            throw SkydiveError.message(
                "Screen Recording permission is missing. Open System Settings → Privacy & Security → Screen & System Audio Recording and enable Skydive Clone."
            )
        }

        let context = try await resolveContext()
        let filter = context.filter
        let displayFrame = context.displayFrame
        let displayPixelWidth = context.displayWidth
        let displayPixelHeight = context.displayHeight
        let displayID = context.displayID

        let width = min(maxWidth, displayPixelWidth)
        let height = max(1, Int((Double(displayPixelHeight) * Double(width) / Double(displayPixelWidth)).rounded()))

        if streamEnabled && !forceOneShot {
            do {
                return try await captureViaStream(
                    context: context, width: width, height: height, quality: quality
                )
            } catch {
                debugLog("capture: stream path failed (\(error.localizedDescription)); falling back to one-shot")
                stopStream()
            }
        }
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

    /// Captures every display once (one enumeration for all), each excluding
    /// this app's own windows. Ordered left-to-right, top-to-bottom like the
    /// native thumbnail strip. Used by the multi-display composite path;
    /// single-display setups keep using the streaming path above.
    func captureAllDisplays(maxWidth: Int, quality: Double) async throws -> [CapturedFrame] {
        guard CGPreflightScreenCaptureAccess() else {
            throw SkydiveError.message("Screen Recording permission is missing.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownPID = getpid()
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let displays = content.displays.sorted {
            let a = CGDisplayBounds($0.displayID), b = CGDisplayBounds($1.displayID)
            return a.minY != b.minY ? a.minY < b.minY : a.minX < b.minX
        }
        var frames: [CapturedFrame] = []
        for display in displays where display.width > 0 && display.height > 0 {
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
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = ScreenCaptureService.jpegData(from: image, quality: quality) else { continue }
            frames.append(CapturedFrame(
                data: jpeg,
                imageWidth: image.width,
                imageHeight: image.height,
                displayFrame: CGDisplayBounds(display.displayID),
                displayID: display.displayID,
                capturedAt: Date()
            ))
        }
        return frames
    }

    // MARK: - Capture context & streaming internals

    private func resolveContext() async throws -> CachedContext {
        let mainID = CGMainDisplayID()
        if let cached = cachedContext, cached.displayID == mainID,
           Date().timeIntervalSince(cached.cachedAt) < Self.cacheTTL {
            debugLog("capture: reusing cached SCShareableContent")
            return cached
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
        let resolved = CachedContext(
            filter: SCContentFilter(display: display, excludingWindows: ownWindows),
            displayFrame: CGDisplayBounds(display.displayID),
            displayWidth: display.width,
            displayHeight: display.height,
            displayID: display.displayID,
            cachedAt: Date()
        )
        cachedContext = resolved
        return resolved
    }

    private func captureViaStream(context: CachedContext, width: Int, height: Int, quality: Double) async throws -> CapturedFrame {
        try await ensureStream(context: context, width: width, height: height)
        // Prefer a frame produced after this call began, so actions that
        // were just executed are actually reflected in the screenshot.
        let requestedAt = Date()
        let deadline = requestedAt.addingTimeInterval(0.6)
        var image: CGImage?
        while Date() < deadline {
            let fresh = streamLock.withLock { () -> CGImage? in
                latestStreamImageAt >= requestedAt.addingTimeInterval(-0.01) ? latestStreamImage : nil
            }
            if let fresh { image = fresh; break }
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        var frameAt = Date.distantPast
        if image == nil {
            // A static screen produces no new stream frames (identical
            // pixels); serve the latest one — but only while the stream is
            // healthy. A failed stream must throw so the caller falls back
            // to a one-shot capture instead of acting on a stale frame
            // dressed up with a fresh timestamp.
            let cached = streamLock.withLock { () -> (image: CGImage?, at: Date, failed: Bool) in
                (latestStreamImage, latestStreamImageAt, streamFailed)
            }
            if cached.failed {
                throw SkydiveError.message("capture stream failed; falling back to one-shot")
            }
            image = cached.image
            frameAt = cached.at
        } else {
            frameAt = streamLock.withLock { latestStreamImageAt }
        }
        guard let image else {
            throw SkydiveError.message("stream produced no frame in time")
        }
        let hash = Self.frameHash(image)
        streamLock.withLock {
            streamFramesServed += 1
            if hash != lastServedFrameHash {
                streamFramesChanged += 1
                lastServedFrameHash = hash
            }
        }
        guard let jpeg = ScreenCaptureService.jpegData(from: image, quality: quality) else {
            throw SkydiveError.message("Could not encode the streamed capture as JPEG.")
        }
        scheduleStreamIdleStop()
        return CapturedFrame(
            data: jpeg,
            imageWidth: image.width,
            imageHeight: image.height,
            displayFrame: context.displayFrame,
            displayID: context.displayID,
            capturedAt: frameAt
        )
    }

    private func ensureStream(context: CachedContext, width: Int, height: Int) async throws {
        let needsRestart = streamLock.withLock {
            streamFailed || stream == nil || streamSize?.width != width || streamSize?.height != height
                || streamDisplayID != context.displayID
        }
        if !needsRestart { return }
        stopStream()

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true

        let output = CaptureStreamOutput()
        output.onImage = { [weak self, weak output] image in
            guard let self, let output else { return }
            self.streamLock.withLock {
                // A retired stream's in-flight callback must not overwrite
                // the new stream's frames after a restart (e.g. display
                // switch): only the current output may publish.
                guard self.streamOutput === output else { return }
                self.latestStreamImage = image
                self.latestStreamImageAt = Date()
                self.streamFramesReceived += 1
            }
        }
        let newStream = SCStream(filter: context.filter, configuration: config, delegate: self)
        do {
            try newStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "com.skydiveclone.capture-stream"))
        } catch {
            throw SkydiveError.message("could not add stream output: \(error.localizedDescription)")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            newStream.startCapture { error in
                if let error {
                    continuation.resume(throwing: SkydiveError.message("stream start failed: \(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        streamLock.withLock {
            stream = newStream
            streamOutput = output
            streamSize = (width, height)
            streamDisplayID = context.displayID
        }
        debugLog("capture: SCStream started \(width)x\(height)")
    }

    private func stopStream() {
        streamLock.lock()
        let running = stream
        stream = nil
        streamOutput = nil
        streamSize = nil
        streamDisplayID = nil
        latestStreamImage = nil
        latestStreamImageAt = .distantPast
        streamFailed = false
        streamLock.unlock()
        running?.stopCapture { _ in }
    }

    /// The stream only needs to live while a task is actively capturing;
    /// stop it after 15 s without a capture to avoid idle CPU/battery cost.
    private func scheduleStreamIdleStop() {
        streamLock.lock()
        lastStreamCaptureAt = Date()
        idleStopItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.streamLock.lock()
            let idle = Date().timeIntervalSince(self.lastStreamCaptureAt)
            self.streamLock.unlock()
            if idle >= 15 { self.stopStream() }
        }
        idleStopItem = item
        streamLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: item)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        debugLog("capture: SCStream stopped with error \(error.localizedDescription)")
        streamLock.lock()
        if self.stream === stream {
            self.stream = nil
            streamOutput = nil
            streamSize = nil
            streamDisplayID = nil
            // Drop the cached frame and mark the failure: it must never be
            // served later as if it were the current desktop.
            latestStreamImage = nil
            latestStreamImageAt = .distantPast
            streamFailed = true
        }
        streamLock.unlock()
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
