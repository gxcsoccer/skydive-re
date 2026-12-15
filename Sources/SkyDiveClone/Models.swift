import Foundation
import CoreGraphics

struct CoordinateMapping: Equatable {
    let imageWidth: CGFloat
    let imageHeight: CGFloat
    let displayFrame: CGRect

    func toScreenPoint(x: CGFloat, y: CGFloat) -> CGPoint {
        let clampedX = min(max(x, 0), imageWidth)
        let clampedY = min(max(y, 0), imageHeight)
        let sx = displayFrame.minX + clampedX / max(1, imageWidth) * displayFrame.width
        let sy = displayFrame.minY + clampedY / max(1, imageHeight) * displayFrame.height
        return CGPoint(x: sx, y: sy)
    }

    func toPicturePoint(screenPoint: CGPoint) -> CGPoint {
        let x = (screenPoint.x - displayFrame.minX) / max(1, displayFrame.width) * imageWidth
        let y = (screenPoint.y - displayFrame.minY) / max(1, displayFrame.height) * imageHeight
        return CGPoint(x: x, y: y)
    }

    func scale() -> CGFloat {
        max(1, imageWidth) / max(1, displayFrame.width)
    }
}

struct CapturedFrame {
    let data: Data
    let imageWidth: Int
    let imageHeight: Int
    let displayFrame: CGRect
    let displayID: CGDirectDisplayID
    let capturedAt: Date
    /// Set when this frame is a multi-display composite; nil for single display.
    var compositeLayout: CompositeDisplayLayout? = nil

    var mapping: CoordinateMapping {
        CoordinateMapping(
            imageWidth: CGFloat(imageWidth),
            imageHeight: CGFloat(imageHeight),
            displayFrame: displayFrame
        )
    }

    var dataURL: String {
        "data:image/jpeg;base64,\(data.base64EncodedString())"
    }
}

/// Layout of the multi-display composite screenshot (mirrors the native
/// app's `MultiDisplayComposition`): the active display large on top, one
/// thumbnail per display in a strip below. Model coordinates are composite
/// pixels; this type translates them back to per-display screen points.
/// Clicking a thumbnail means "peek" — switch the large view to that
/// display instead of clicking through.
struct CompositeDisplayLayout {
    struct DisplayInfo {
        let displayID: CGDirectDisplayID
        let displayFrame: CGRect
        let imageWidth: Int
        let imageHeight: Int
    }

    let compositeWidth: Int
    let compositeHeight: Int
    let activeIndex: Int
    let activeRect: CGRect
    let thumbnailRects: [CGRect]
    let displays: [DisplayInfo]

    enum Hit {
        case active(imagePoint: CGPoint)
        case thumbnail(index: Int)
        case outside
    }

    func hitTest(x: CGFloat, y: CGFloat) -> Hit {
        let point = CGPoint(x: x, y: y)
        if activeRect.contains(point), displays.indices.contains(activeIndex) {
            return .active(imagePoint: CGPoint(x: x - activeRect.minX, y: y - activeRect.minY))
        }
        for (index, rect) in thumbnailRects.enumerated() where rect.contains(point) {
            return .thumbnail(index: index)
        }
        return .outside
    }

    /// Maps a point given in active-display image pixels to screen points.
    func activeScreenPoint(imagePoint: CGPoint) -> CGPoint {
        guard displays.indices.contains(activeIndex) else { return imagePoint }
        let info = displays[activeIndex]
        let mapping = CoordinateMapping(
            imageWidth: CGFloat(info.imageWidth),
            imageHeight: CGFloat(info.imageHeight),
            displayFrame: info.displayFrame
        )
        return mapping.toScreenPoint(x: imagePoint.x, y: imagePoint.y)
    }

    var activeDisplayID: CGDirectDisplayID? {
        displays.indices.contains(activeIndex) ? displays[activeIndex].displayID : nil
    }
}

enum ActionSpeed: String {
    case deliberate
    case balanced
    case fast

    var pointsPerSecond: Double {
        switch self {
        case .deliberate: return 650
        case .balanced: return 1500
        case .fast: return 3600
        }
    }

    var title: String {
        rawValue.capitalized
    }
}

enum AgentStatus: Equatable {
    case idle
    case listening
    case hearing(String)
    case transcribing
    case capturing
    case thinking
    case acting(String)
    case waitingForConfirmation
    case speaking
    case finished
    case stopped
    case failed(String)

    var text: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening…"
        case .hearing(let partial): return "🎙 \(partial)"
        case .transcribing: return "Transcribing…"
        case .capturing: return "Looking at the screen…"
        case .thinking: return "Thinking…"
        case .acting(let summary): return summary
        case .waitingForConfirmation: return "Waiting for confirmation…"
        case .speaking: return "Speaking…"
        case .finished: return "Done"
        case .stopped: return "Stopped"
        case .failed(let message): return "Error: \(message)"
        }
    }

    var isBusy: Bool {
        switch self {
        case .capturing, .thinking, .acting, .waitingForConfirmation, .speaking, .transcribing: return true
        default: return false
        }
    }
}

struct ComputerActionSummary {
    let type: String
    let detail: String
}
