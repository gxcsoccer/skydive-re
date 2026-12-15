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
        let frame = try await captureService.capturePrimaryDisplay(maxWidth: imageMaxWidth, quality: jpegQuality)
        debugLog("driver.captureFrame captured \(frame.imageWidth)x\(frame.imageHeight)")
        let mapping = frame.mapping
        if let overlay {
            debugLog("driver.captureFrame updating overlay mapping")
            await MainActor.run { overlay.updateMapping(mapping) }
            debugLog("driver.captureFrame overlay mapping updated")
        }
        frameLock.lock()
        frameIndex += 1
        let index = frameIndex
        frameLock.unlock()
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
        let executor = self.executor
        let speed = self.speed
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInteractive).async {
                do {
                    try executor.execute(
                        actions: actions,
                        mapping: mapping,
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
            return (false, "no app matching '\(trimmed)' found in /Applications, /System/Applications or ~/Applications")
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
            "/System/Applications",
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
