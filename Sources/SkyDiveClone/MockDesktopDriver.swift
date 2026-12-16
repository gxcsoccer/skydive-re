import Foundation
import CoreGraphics
import ImageIO

/// A deterministic synthetic desktop used by `--mock-e2e` to exercise the real OpenAI computer-use loop.
final class MockDesktopDriver: DesktopDriver {
    private let closedFrame: CapturedFrame
    private let openFrame: CapturedFrame
    private(set) var isOpen = false
    private(set) var executedActions: [[String: Any]] = []
    private(set) var overlayCommands: [[String]] = []
    let buttonRect = CGRect(x: 60, y: 280, width: 500, height: 80)

    init(closedPath: String, openPath: String) throws {
        closedFrame = try MockDesktopDriver.loadFrame(path: closedPath)
        openFrame = try MockDesktopDriver.loadFrame(path: openPath)
    }

    func captureFrame(forceOneShot: Bool) async throws -> CapturedFrame {
        let source = isOpen ? openFrame : closedFrame
        return CapturedFrame(data: source.data, imageWidth: source.imageWidth, imageHeight: source.imageHeight,
                             displayFrame: source.displayFrame, displayID: source.displayID, capturedAt: Date())
    }

    func executeActions(
        _ actions: [[String: Any]],
        mapping: CoordinateMapping,
        token: CancellationToken,
        trace: @escaping (String) -> Void
    ) async throws -> BatchResult {
        for action in actions {
            trace(ActionExecutor.summarize(action))
            executedActions.append(action)
            let type = (action["type"] as? String ?? "").lowercased()
            if type == "click" || type == "double_click" {
                let x = (action["x"] as? NSNumber)?.doubleValue ?? -1
                let y = (action["y"] as? NSNumber)?.doubleValue ?? -1
                let point = CGPoint(x: x, y: y)
                if buttonRect.contains(point) {
                    isOpen = true
                }
            }
        }
        return BatchResult(executed: actions.count)
    }

    func openApp(name: String) async -> (ok: Bool, message: String) {
        (true, "opened \(name) (mock)")
    }

    func applyOverlay(commands: [String]) async -> (applied: Int, errors: [String]) {
        overlayCommands.append(commands)
        return (commands.count, [])
    }

    static func loadFrame(path: String) throws -> CapturedFrame {
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            throw SkydiveError.message("Could not read image dimensions for \(path)")
        }
        return CapturedFrame(
            data: data,
            imageWidth: width,
            imageHeight: height,
            displayFrame: CGRect(x: 0, y: 0, width: width, height: height),
            displayID: CGMainDisplayID(),
            capturedAt: Date()
        )
    }
}
