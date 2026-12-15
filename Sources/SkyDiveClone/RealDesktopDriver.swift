import Foundation
import CoreGraphics
import AppKit

final class RealDesktopDriver: DesktopDriver {
    let captureService: ScreenCaptureService
    let executor: ActionExecutor
    let overlay: OverlayController?
    let imageMaxWidth: Int
    let jpegQuality: Double
    let saveFramesDirectory: URL?
    var speed: ActionSpeed

    private let frameLock = NSLock()
    private var frameIndex = 0
    /// Multi-display state: which display is shown large, and the layout of
    /// the most recent composite frame (nil in single-display mode).
    private var activeDisplayID: CGDirectDisplayID?
    private var lastLayout: CompositeDisplayLayout?
    private var displayCountCache: (count: Int, at: Date)?

    init(
        captureService: ScreenCaptureService,
        executor: ActionExecutor,
        overlay: OverlayController?,
        imageMaxWidth: Int,
        jpegQuality: Double,
        speed: ActionSpeed,
        saveFramesDirectory: URL? = nil
    ) {
        self.captureService = captureService
        self.executor = executor
        self.overlay = overlay
        self.imageMaxWidth = imageMaxWidth
        self.jpegQuality = jpegQuality
        self.speed = speed
        self.saveFramesDirectory = saveFramesDirectory
        if let saveFramesDirectory {
            try? FileManager.default.createDirectory(at: saveFramesDirectory, withIntermediateDirectories: true)
        }
        executor.onCursorMove = { [weak overlay] point in
            Task { @MainActor in overlay?.showCursor(at: point) }
        }
        executor.onCursorHide = { [weak overlay] in
            Task { @MainActor in overlay?.hideCursor() }
        }
    }

    func captureFrame() async throws -> CapturedFrame {
        debugLog("driver.captureFrame start")
        // Multi-display path: composite of all displays when more than one is
        // attached (count is cached briefly to keep the single-display path
        // on the low-latency stream).
        let multiFrames: [CapturedFrame]
        if let cache = displayCountCache, Date().timeIntervalSince(cache.at) < 60, cache.count <= 1 {
            multiFrames = []
        } else {
            multiFrames = (try? await captureService.captureAllDisplays(maxWidth: imageMaxWidth, quality: jpegQuality)) ?? []
            displayCountCache = (multiFrames.count, Date())
        }
        var frame: CapturedFrame
        if multiFrames.count > 1, let composite = Self.makeComposite(frames: multiFrames, activeDisplayID: activeDisplayID) {
            frame = composite
            lastLayout = composite.compositeLayout
            activeDisplayID = composite.compositeLayout?.activeDisplayID
            debugLog("driver.captureFrame composite \(frame.imageWidth)x\(frame.imageHeight) active=\(activeDisplayID ?? 0)")
        } else {
            frame = try await captureService.capturePrimaryDisplay(maxWidth: imageMaxWidth, quality: jpegQuality)
            lastLayout = nil
            debugLog("driver.captureFrame captured \(frame.imageWidth)x\(frame.imageHeight)")
        }
        let mapping: CoordinateMapping
        if let layout = frame.compositeLayout, layout.displays.indices.contains(layout.activeIndex) {
            let info = layout.displays[layout.activeIndex]
            mapping = CoordinateMapping(imageWidth: CGFloat(info.imageWidth), imageHeight: CGFloat(info.imageHeight), displayFrame: info.displayFrame)
        } else {
            mapping = frame.mapping
        }
        if let overlay {
            debugLog("driver.captureFrame updating overlay mapping")
            await MainActor.run { overlay.updateMapping(mapping) }
            debugLog("driver.captureFrame overlay mapping updated")
        }
        let index = frameLock.withLock { () -> Int in
            frameIndex += 1
            return frameIndex
        }
        if let dir = saveFramesDirectory {
            let url = dir.appendingPathComponent(String(format: "frame-%03d.jpg", index))
            try? frame.data.write(to: url, options: .atomic)
        }
        return frame
    }

    func executeActions(
        _ actions: [[String: Any]],
        mapping: CoordinateMapping,
        token: CancellationToken,
        trace: @escaping (String) -> Void
    ) async throws {
        var effectiveActions = actions
        var effectiveMapping = mapping
        if let layout = lastLayout {
            let translated = Self.translate(actions, layout: layout)
            if let peeked = translated.peekedDisplayID {
                activeDisplayID = peeked
                trace("peek: switching large view to display \(peeked)")
            }
            effectiveActions = translated.actions
            if layout.displays.indices.contains(layout.activeIndex) {
                let info = layout.displays[layout.activeIndex]
                effectiveMapping = CoordinateMapping(
                    imageWidth: CGFloat(info.imageWidth),
                    imageHeight: CGFloat(info.imageHeight),
                    displayFrame: info.displayFrame
                )
            }
            if effectiveActions.isEmpty { return }
        }
        let executor = self.executor
        let speed = self.speed
        let finalActions = effectiveActions
        let finalMapping = effectiveMapping
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInteractive).async {
                do {
                    try executor.execute(
                        actions: finalActions,
                        mapping: finalMapping,
                        speed: speed,
                        token: token
                    ) { line in
                        DispatchQueue.main.async { trace(line) }
                    }
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Builds the composite screenshot: active display large, thumbnails of
    /// every display below (active one's thumbnail outlined in red, like
    /// the native red thumbnail outline).
    static func makeComposite(frames: [CapturedFrame], activeDisplayID requestedActive: CGDirectDisplayID?) -> CapturedFrame? {
        guard frames.count > 1 else { return frames.first }
        // The large view follows the mouse by default (native behavior).
        let mouse = CGEvent(source: nil)?.location ?? .zero
        var activeIndex = frames.firstIndex { $0.displayFrame.contains(mouse) }
            ?? requestedActive.flatMap { id in frames.firstIndex { $0.displayID == id } }
            ?? frames.firstIndex { $0.displayID == CGMainDisplayID() }
            ?? 0
        if !frames.indices.contains(activeIndex) { activeIndex = 0 }
        let active = frames[activeIndex]
        let width = active.imageWidth
        let thumbWidth = width / frames.count
        let thumbHeights = frames.map { frame -> Int in
            max(1, Int((Double(frame.imageHeight) * Double(thumbWidth) / Double(max(1, frame.imageWidth))).rounded()))
        }
        let thumbHeight = min(240, thumbHeights.max() ?? 1)
        let totalHeight = active.imageHeight + thumbHeight

        guard let context = CGContext(
            data: nil, width: width, height: totalHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: totalHeight))
        // CGContext origin is bottom-left; the active image occupies the top.
        func draw(_ image: CGImage, in rect: CGRect) {
            let flipped = CGRect(x: rect.minX, y: CGFloat(totalHeight) - rect.maxY, width: rect.width, height: rect.height)
            context.draw(image, in: flipped)
        }
        guard let activeImage = cgImage(from: active.data) else { return nil }
        draw(activeImage, in: CGRect(x: 0, y: 0, width: width, height: active.imageHeight))
        var thumbRects: [CGRect] = []
        for (index, frame) in frames.enumerated() {
            let rect = CGRect(x: index * thumbWidth, y: active.imageHeight, width: thumbWidth, height: thumbHeight)
            thumbRects.append(rect)
            if let image = cgImage(from: frame.data) {
                draw(image, in: rect)
            }
            if index == activeIndex {
                let flipped = CGRect(x: rect.minX, y: CGFloat(totalHeight) - rect.maxY, width: rect.width, height: rect.height)
                context.setStrokeColor(CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 1))
                context.setLineWidth(5)
                context.stroke(flipped)
            }
        }
        guard let compositeImage = context.makeImage(),
              let jpeg = ScreenCaptureService.jpegData(from: compositeImage, quality: 0.72) else { return nil }
        let layout = CompositeDisplayLayout(
            compositeWidth: width,
            compositeHeight: totalHeight,
            activeIndex: activeIndex,
            activeRect: CGRect(x: 0, y: 0, width: width, height: active.imageHeight),
            thumbnailRects: thumbRects,
            displays: frames.map {
                CompositeDisplayLayout.DisplayInfo(displayID: $0.displayID, displayFrame: $0.displayFrame, imageWidth: $0.imageWidth, imageHeight: $0.imageHeight)
            }
        )
        var result = CapturedFrame(
            data: jpeg,
            imageWidth: width,
            imageHeight: totalHeight,
            displayFrame: active.displayFrame,
            displayID: active.displayID,
            capturedAt: Date()
        )
        result.compositeLayout = layout
        return result
    }

    /// Translates composite-pixel actions into active-display image pixels.
    /// A hit on a thumbnail is a peek: switch displays and discard the rest
    /// of the batch, whose coordinates referred to the old large view
    /// (the native app likewise drops stale-context commands).
    static func translate(_ actions: [[String: Any]], layout: CompositeDisplayLayout) -> (actions: [[String: Any]], peekedDisplayID: CGDirectDisplayID?) {
        var output: [[String: Any]] = []
        func number(_ value: Any?) -> Double? {
            if let v = value as? Double { return v }
            if let v = value as? Int { return Double(v) }
            if let v = value as? NSNumber { return v.doubleValue }
            return nil
        }
        for action in actions {
            let type = (action["type"] as? String ?? "").lowercased()
            if let x = number(action["x"]), let y = number(action["y"]) {
                switch layout.hitTest(x: CGFloat(x), y: CGFloat(y)) {
                case .thumbnail(let index):
                    return (output, layout.displays.indices.contains(index) ? layout.displays[index].displayID : nil)
                case .active(let point):
                    var copy = action
                    copy["x"] = Double(point.x)
                    copy["y"] = Double(point.y)
                    output.append(copy)
                case .outside:
                    continue
                }
            } else if type == "drag", let path = action["path"] as? [Any], let first = path.first as? [Any], first.count >= 2,
                      let fx = number(first[0]), let fy = number(first[1]) {
                switch layout.hitTest(x: CGFloat(fx), y: CGFloat(fy)) {
                case .thumbnail(let index):
                    return (output, layout.displays.indices.contains(index) ? layout.displays[index].displayID : nil)
                case .active:
                    output.append(action) // path mapping handled by executor's active mapping via screen conversion below
                case .outside:
                    continue
                }
            } else {
                output.append(action)
            }
            _ = type
        }
        return (output, nil)
    }

    static func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    func applyOverlay(commands: [String]) async -> (applied: Int, errors: [String]) {
        if let overlay {
            return await MainActor.run { overlay.apply(commands: commands) }
        }
        // Headless mode has no window, but we still validate commands so tool feedback is accurate.
        var applied = 0
        var errors: [String] = []
        for command in commands {
            do {
                _ = try DrawingCommandParser.parse(command)
                applied += 1
            } catch {
                errors.append("\(command): \(error.localizedDescription)")
            }
        }
        return (applied, errors)
    }

    /// Launches/activates an app by name. Matching accepts the on-disk file
    /// name plus the bundle's display/localized names, so a localized user
    /// request ("网易云音乐") finds `NeteaseMusic.app` without Spotlight.
    func openApp(name: String) async -> (ok: Bool, message: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "empty app name") }
        guard let appURL = Self.findApplication(named: trimmed) else {
            return (false, "no app matching '\(trimmed)' found in /Applications, /System/Applications, their Utilities subfolders, or ~/Applications")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
            return (true, "opened \(app.localizedName ?? appURL.deletingPathExtension().lastPathComponent)")
        } catch {
            return (false, "failed to open \(appURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    static func findApplication(named name: String) -> URL? {
        let fm = FileManager.default
        let searchDirs = [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]
        let target = name.lowercased()
        var firstCandidate: URL?
        for dir in searchDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.lowercased().hasSuffix(".app") {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(entry)
                let stem = (entry as NSString).deletingPathExtension
                if stem.lowercased() == target { return url }
                if firstCandidate == nil {
                    let bundle = Bundle(url: url)
                    let displayNames = [
                        bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                        bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
                        bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String,
                        bundle?.localizedInfoDictionary?["CFBundleName"] as? String
                    ].compactMap { $0?.lowercased() }
                    if displayNames.contains(target) { firstCandidate = url }
                }
            }
        }
        return firstCandidate
    }

    func releaseAllInputs() {
        executor.releaseAll()
    }
}
