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
