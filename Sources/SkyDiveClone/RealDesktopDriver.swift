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
    /// Display the mouse was last seen on; a peeked display stays large
    /// until the mouse actually crosses to another display.
    private var lastMouseDisplayID: CGDirectDisplayID?
    /// When false, only the main display is captured (privacy scope limit).
    let multiDisplayEnabled: Bool
    /// Fired once, the first time a composite (multi-display) frame is used,
    /// so the UI can tell the user the capture scope widened.
    var onMultiDisplayActivated: (() -> Void)?
    private var multiDisplayNoticeSent = false

    init(
        captureService: ScreenCaptureService,
        executor: ActionExecutor,
        overlay: OverlayController?,
        imageMaxWidth: Int,
        jpegQuality: Double,
        speed: ActionSpeed,
        saveFramesDirectory: URL? = nil,
        multiDisplayEnabled: Bool = true
    ) {
        self.captureService = captureService
        self.executor = executor
        self.overlay = overlay
        self.imageMaxWidth = imageMaxWidth
        self.jpegQuality = jpegQuality
        self.speed = speed
        self.saveFramesDirectory = saveFramesDirectory
        self.multiDisplayEnabled = multiDisplayEnabled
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

    func captureFrame(forceOneShot: Bool) async throws -> CapturedFrame {
        debugLog("driver.captureFrame start")
        // Multi-display path: composite of all displays when more than one is
        // attached. The count comes from CGGetActiveDisplayList (cheap), not
        // from a throwaway full capture every 60 s.
        let multiFrames: [CapturedFrame]
        if multiDisplayEnabled, Self.activeDisplayCount() > 1 {
            multiFrames = (try? await captureService.captureAllDisplays(maxWidth: imageMaxWidth, quality: jpegQuality)) ?? []
        } else {
            multiFrames = []
        }
        var frame: CapturedFrame
        if multiFrames.count > 1, let composite = Self.makeComposite(frames: multiFrames, activeDisplayID: activeDisplayID, lastMouseDisplayID: &lastMouseDisplayID, quality: jpegQuality) {
            if !multiDisplayNoticeSent {
                multiDisplayNoticeSent = true
                onMultiDisplayActivated?()
            }
            frame = composite
            lastLayout = composite.compositeLayout
            activeDisplayID = composite.compositeLayout?.activeDisplayID
            debugLog("driver.captureFrame composite \(frame.imageWidth)x\(frame.imageHeight) active=\(activeDisplayID ?? 0)")
        } else {
            frame = try await captureService.capturePrimaryDisplay(maxWidth: imageMaxWidth, quality: jpegQuality, forceOneShot: forceOneShot)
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
            let displayID = frame.displayID
            await MainActor.run { overlay.updateMapping(mapping, displayID: displayID) }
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
    ) async throws -> BatchResult {
        var effectiveActions = actions
        var effectiveMapping = mapping
        var pendingPeek: CGDirectDisplayID?
        if let layout = lastLayout {
            let translated = Self.translate(actions, layout: layout)
            pendingPeek = translated.peekedDisplayID
            effectiveActions = translated.actions
            if layout.displays.indices.contains(layout.activeIndex) {
                let info = layout.displays[layout.activeIndex]
                effectiveMapping = CoordinateMapping(
                    imageWidth: CGFloat(info.imageWidth),
                    imageHeight: CGFloat(info.imageHeight),
                    displayFrame: info.displayFrame
                )
            }
        }
        let executor = self.executor
        let speed = self.speed
        let finalActions = effectiveActions
        let finalMapping = effectiveMapping
        let executed = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            DispatchQueue.global(qos: .userInteractive).async {
                do {
                    let executed = try executor.execute(
                        actions: finalActions,
                        mapping: finalMapping,
                        speed: speed,
                        token: token
                    ) { line in
                        DispatchQueue.main.async { trace(line) }
                    }
                    continuation.resume(returning: executed)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if executed == finalActions.count, let pendingPeek {
            activeDisplayID = pendingPeek
            trace("peek: switching large view to display \(pendingPeek)")
        }
        return BatchResult(executed: executed, peeked: pendingPeek != nil && executed == finalActions.count)
    }

    /// Builds the composite screenshot: active display large, thumbnails of
    /// every display below (active one's thumbnail outlined in red, like
    /// the native red thumbnail outline).
    /// Convenience builder without mouse tracking: the requested display
    /// is always the large one. Used by tests and one-shot composites.
    static func makeComposite(frames: [CapturedFrame], activeDisplayID requestedActive: CGDirectDisplayID?, quality: Double = 0.72) -> CapturedFrame? {
        var tracker: CGDirectDisplayID?
        return makeComposite(frames: frames, activeDisplayID: requestedActive, lastMouseDisplayID: &tracker, quality: quality, followsMouse: false)
    }

    static func makeComposite(
        frames: [CapturedFrame],
        activeDisplayID requestedActive: CGDirectDisplayID?,
        lastMouseDisplayID: inout CGDirectDisplayID?,
        quality: Double,
        followsMouse: Bool = true
    ) -> CapturedFrame? {
        guard frames.count > 1 else { return frames.first }
        // The large view follows the mouse by default (native behavior),
        // but a peeked display stays large until the mouse actually crosses
        // to another display — peek does not move the mouse, so the mouse's
        // display must not immediately win again on the next frame.
        let mouseDisplayID: CGDirectDisplayID?
        if followsMouse {
            let mouse = CGEvent(source: nil)?.location ?? .zero
            mouseDisplayID = frames.first { $0.displayFrame.contains(mouse) }?.displayID
        } else {
            mouseDisplayID = nil
        }
        var activeIndex = Self.resolveActiveIndex(
            frames: frames,
            mouseDisplayID: mouseDisplayID,
            requestedActive: requestedActive,
            lastMouseDisplayID: &lastMouseDisplayID
        )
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
              let jpeg = ScreenCaptureService.jpegData(from: compositeImage, quality: quality) else { return nil }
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

    /// Number of currently active displays, straight from Quartz — cheap
    /// enough to ask on every capture (no throwaway screenshot needed).
    static func activeDisplayCount() -> Int {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return Int(count)
    }

    /// Decides which display is shown large. The mouse's display wins only
    /// when the mouse has actually moved to a different display since the
    /// last frame; otherwise an explicitly peeked display (`requestedActive`)
    /// stays in charge. Pure and unit-tested.
    static func resolveActiveIndex(
        frames: [CapturedFrame],
        mouseDisplayID: CGDirectDisplayID?,
        requestedActive: CGDirectDisplayID?,
        lastMouseDisplayID: inout CGDirectDisplayID?
    ) -> Int {
        func index(of id: CGDirectDisplayID?) -> Int? {
            guard let id else { return nil }
            return frames.firstIndex { $0.displayID == id }
        }
        if let mouseDisplayID, mouseDisplayID != lastMouseDisplayID, let mouseIndex = index(of: mouseDisplayID) {
            lastMouseDisplayID = mouseDisplayID
            return mouseIndex
        }
        if let requestedIndex = index(of: requestedActive) {
            return requestedIndex
        }
        if let mouseIndex = index(of: mouseDisplayID) {
            return mouseIndex
        }
        return index(of: CGMainDisplayID()) ?? 0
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
            // The executor accepts string coordinates, so the translator
            // must understand them too — anything it cannot parse would
            // otherwise slip past verification and still execute.
            if let v = value as? String { return Double(v) }
            return nil
        }
        for action in actions {
            let type = (action["type"] as? String ?? "").lowercased()
            // Drag is checked before the generic x/y branch: a drag may
            // also carry x/y keys, and its path is what actually executes.
            if type == "drag", let rawPath = action["path"] as? [Any], !rawPath.isEmpty {
                // Normalize both point formats ([x, y] and {"x":..,"y":..});
                // the object format previously fell through untranslated.
                var points: [(x: Double, y: Double, rewrite: (CGPoint) -> Any)] = []
                var malformed = false
                for item in rawPath {
                    if let pair = item as? [Any], pair.count >= 2, let px = number(pair[0]), let py = number(pair[1]) {
                        points.append((px, py, { point in [Double(point.x), Double(point.y)] as Any }))
                    } else if let dict = item as? [String: Any], let px = number(dict["x"]), let py = number(dict["y"]) {
                        points.append((px, py, { point in
                            var copy = dict
                            copy["x"] = Double(point.x)
                            copy["y"] = Double(point.y)
                            return copy as Any
                        }))
                    } else {
                        malformed = true
                        break
                    }
                }
                // A drag that cannot be fully verified must not execute at
                // all: passing it through raw would let composite
                // coordinates reach the real desktop. The rest of the batch
                // was planned on top of this drag, so it is discarded too.
                if malformed || points.isEmpty {
                    return (output, nil)
                }
                switch layout.hitTest(x: CGFloat(points[0].x), y: CGFloat(points[0].y)) {
                case .thumbnail(let index):
                    return (output, layout.displays.indices.contains(index) ? layout.displays[index].displayID : nil)
                case .outside:
                    return (output, nil)
                case .active:
                    // Every point must stay inside the large view; a path
                    // crossing the thumbnail strip would otherwise run
                    // against the real desktop with composite coordinates.
                    var translatedPath: [Any] = []
                    var staysActive = true
                    for point in points {
                        switch layout.hitTest(x: CGFloat(point.x), y: CGFloat(point.y)) {
                        case .active(let imagePoint):
                            translatedPath.append(point.rewrite(imagePoint))
                        default:
                            staysActive = false
                        }
                        if !staysActive { break }
                    }
                    if staysActive {
                        var copy = action
                        copy["path"] = translatedPath
                        output.append(copy)
                    } else {
                        // The path leaves the large view midway; the rest
                        // of the batch builds on it, so it stops here.
                        return (output, nil)
                    }
                }
            } else if let x = number(action["x"]), let y = number(action["y"]) {
                switch layout.hitTest(x: CGFloat(x), y: CGFloat(y)) {
                case .thumbnail(let index):
                    return (output, layout.displays.indices.contains(index) ? layout.displays[index].displayID : nil)
                case .active(let point):
                    var copy = action
                    copy["x"] = Double(point.x)
                    copy["y"] = Double(point.y)
                    output.append(copy)
                case .outside:
                    return (output, nil)
                }
            } else {
                output.append(action)
            }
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
