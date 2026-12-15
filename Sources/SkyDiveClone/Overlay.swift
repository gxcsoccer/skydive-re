import Foundation
import AppKit
import CoreGraphics

enum OverlayCommand {
    case annotation(Annotation)
    case clear
    case remove(String)
}

struct Annotation {
    var id: String?
    var kind: Kind
    var points: [CGPoint]          // picture pixels, y down
    var color: NSColor             // main stroke / text color
    var fill: NSColor?
    var width: CGFloat
    var radius: CGFloat
    var startAngle: CGFloat
    var endAngle: CGFloat
    var text: String?
    var fontSize: CGFloat
    var fontName: String?
    var emphasized: Bool

    enum Kind: String {
        case line
        case rect
        case circle
        case arc
        case polyline
        case label
        case platter
        case arrow
    }
}

enum DrawingColor {
    static func parse(_ raw: String) -> NSColor? {
        let lower = raw.lowercased()
        let named: [String: NSColor] = [
            "red": .systemRed, "orange": .systemOrange, "yellow": .systemYellow,
            "green": .systemGreen, "blue": .systemBlue, "purple": .systemPurple,
            "pink": .systemPink, "teal": .systemTeal, "indigo": .systemIndigo,
            "cyan": .systemCyan, "mint": .systemMint, "brown": .systemBrown,
            "white": .white, "black": .black, "gray": .systemGray, "grey": .systemGray,
            "clear": .clear
        ]
        if let color = named[lower] { return color }
        if lower.hasPrefix("#") {
            return parseHex(String(lower.dropFirst()))
        }
        return nil
    }

    private static func parseHex(_ hex: String) -> NSColor? {
        var value: UInt64 = 0
        guard Scanner(string: hex).scanHexInt64(&value) else { return nil }
        switch hex.count {
        case 6:
            return NSColor(
                srgbRed: CGFloat((value >> 16) & 0xff) / 255.0,
                green: CGFloat((value >> 8) & 0xff) / 255.0,
                blue: CGFloat(value & 0xff) / 255.0,
                alpha: 1.0
            )
        case 8:
            return NSColor(
                srgbRed: CGFloat((value >> 24) & 0xff) / 255.0,
                green: CGFloat((value >> 16) & 0xff) / 255.0,
                blue: CGFloat((value >> 8) & 0xff) / 255.0,
                alpha: CGFloat(value & 0xff) / 255.0
            )
        default:
            return nil
        }
    }
}

enum DrawingCommandParser {
    static func parse(_ rawLine: String) throws -> OverlayCommand {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("#") else {
            throw SkydiveError.message("empty drawing command")
        }
        if line == "clear" || line == "clearAnnotations" || line == "clear_annotations" {
            return .clear
        }
        var content = line
        var labelText: String?
        let verb = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init)?.lowercased() ?? ""
        if verb == "label" {
            // Split at the first colon that occurs outside of quotes.
            var inQuote: Character?
            var colonIndex: String.Index?
            var idx = line.startIndex
            while idx < line.endIndex {
                let ch = line[idx]
                if ch == "\"" || ch == "'" {
                    if inQuote == ch { inQuote = nil } else if inQuote == nil { inQuote = ch }
                } else if ch == ":" && inQuote == nil {
                    colonIndex = idx
                    break
                }
                idx = line.index(after: idx)
            }
            guard let colonIndex else {
                throw SkydiveError.message("label needs `: TEXT` after its optional arguments")
            }
            labelText = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            content = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
        }
        var tokens = tokenize(content)
        guard let command = tokens.first?.lowercased() else {
            throw SkydiveError.message("empty drawing command")
        }
        tokens.removeFirst()
        if command == "remove" || command == "erase" || command == "dismiss" {
            guard tokens.count == 1 else {
                throw SkydiveError.message("\(command) needs exactly one drawing id")
            }
            return .remove(tokens[0])
        }
        let kind: Annotation.Kind
        switch command {
        case "line": kind = .line
        case "arrow": kind = .arrow
        case "rect", "rectangle": kind = .rect
        case "circle": kind = .circle
        case "arc": kind = .arc
        case "polyline": kind = .polyline
        case "label": kind = .label
        case "platter": kind = .platter
        default:
            throw SkydiveError.message("unknown drawing command `\(command)`")
        }

        let coordinateCount: Int
        switch kind {
        case .line, .arrow, .rect, .platter: coordinateCount = 2
        case .circle: coordinateCount = 1
        case .arc: coordinateCount = 1
        case .label: coordinateCount = 1
        case .polyline: coordinateCount = 0
        }

        var points: [CGPoint] = []
        if kind == .polyline {
            while let token = tokens.first {
                let sequence = Self.parsePointSequence(token)
                guard !sequence.isEmpty else { break }
                points.append(contentsOf: sequence)
                tokens.removeFirst()
            }
            guard points.count >= 2 else {
                throw SkydiveError.message("polyline needs at least two points")
            }
        } else if kind == .line || kind == .arrow || kind == .rect || kind == .platter {
            // The documented form is one token "X1,Y1,X2,Y2"; the two-token
            // form "X1,Y1 X2,Y2" is accepted as well.
            guard let first = tokens.first else {
                throw SkydiveError.message("\(command) needs coordinate token(s)")
            }
            let sequence = Self.parsePointSequence(first)
            if sequence.count == 2 {
                tokens.removeFirst()
                points = sequence
            } else if sequence.count == 1 {
                tokens.removeFirst()
                guard let second = tokens.first, let point = parsePoint(second) else {
                    throw SkydiveError.message("expected X,Y but got `\(tokens.first ?? "")`")
                }
                tokens.removeFirst()
                points = [sequence[0], point]
            } else {
                throw SkydiveError.message("expected X1,Y1,X2,Y2 but got `\(first)`")
            }
        } else {
            guard tokens.count >= coordinateCount else {
                throw SkydiveError.message("\(command) needs \(coordinateCount) coordinate token(s)")
            }
            for _ in 0..<coordinateCount {
                let token = tokens.removeFirst()
                let values = token.split(separator: ",").compactMap { Double($0) }
                if kind == .circle {
                    guard values.count == 3 else {
                        throw SkydiveError.message("expected CX,CY,R but got `\(token)`")
                    }
                    points = [
                        CGPoint(x: values[0], y: values[1]),
                        CGPoint(x: values[2], y: 0)
                    ]
                } else if kind == .arc {
                    guard values.count == 5 else {
                        throw SkydiveError.message("expected CX,CY,R,START,END but got `\(token)`")
                    }
                    points = [
                        CGPoint(x: values[0], y: values[1]),
                        CGPoint(x: values[2], y: 0),
                        CGPoint(x: values[3], y: values[4])
                    ]
                } else if kind == .label {
                    guard values.count == 2 else {
                        throw SkydiveError.message("expected X,Y but got `\(token)`")
                    }
                    points = [CGPoint(x: values[0], y: values[1])]
                }
            }
        }

        var color: NSColor = .systemBlue
        var colorSet = false
        var fill: NSColor?
        var width: CGFloat = 5
        var radius: CGFloat = 16
        var startAngle: CGFloat = 0
        var endAngle: CGFloat = 360
        var fontSize: CGFloat = 20
        var fontName: String?
        var emphasized = false
        var id: String?

        if kind == .arc, points.count >= 3 {
            startAngle = points[2].x
            endAngle = points[2].y
        }
        if kind == .circle, points.count >= 2 {
            radius = points[1].x
        }

        while let token = tokens.first {
            let lower = token.lowercased()
            switch lower {
            case "stroke":
                tokens.removeFirst()
                guard let value = tokens.first, let parsed = DrawingColor.parse(value) else {
                    throw SkydiveError.message("stroke needs a color")
                }
                color = parsed
                colorSet = true
                tokens.removeFirst()
            case "fill":
                tokens.removeFirst()
                guard let value = tokens.first, let parsed = DrawingColor.parse(value) else {
                    throw SkydiveError.message("fill needs a color")
                }
                fill = parsed
                tokens.removeFirst()
            case "tint":
                tokens.removeFirst()
                guard let value = tokens.first, let parsed = DrawingColor.parse(value) else {
                    throw SkydiveError.message("tint needs a color")
                }
                fill = parsed
                color = parsed
                colorSet = true
                tokens.removeFirst()
            case "width":
                tokens.removeFirst()
                guard let value = tokens.first, let number = Double(value), number > 0 else {
                    throw SkydiveError.message("width needs a positive number")
                }
                width = number
                tokens.removeFirst()
            case "radius":
                tokens.removeFirst()
                guard let value = tokens.first, let number = Double(value), number >= 0 else {
                    throw SkydiveError.message("radius needs a nonnegative number")
                }
                radius = number
                tokens.removeFirst()
            case "size":
                tokens.removeFirst()
                guard let value = tokens.first, let number = Double(value), number > 0 else {
                    throw SkydiveError.message("size needs a positive number")
                }
                fontSize = number
                tokens.removeFirst()
            case "style":
                tokens.removeFirst()
                guard let value = tokens.first else {
                    throw SkydiveError.message("style needs a value")
                }
                fontSize = styleSize(value.lowercased()) ?? fontSize
                tokens.removeFirst()
            case "font":
                tokens.removeFirst()
                guard let value = tokens.first else {
                    throw SkydiveError.message("font needs a name")
                }
                fontName = value
                tokens.removeFirst()
            case "emphasized":
                emphasized = true
                tokens.removeFirst()
            case "id":
                tokens.removeFirst()
                guard let value = tokens.first, !value.isEmpty else {
                    throw SkydiveError.message("id needs a name")
                }
                id = value
                tokens.removeFirst()
            default:
                if let parsed = DrawingColor.parse(token), !colorSet && kind != .label {
                    color = parsed
                    colorSet = true
                    tokens.removeFirst()
                } else if let parsed = DrawingColor.parse(token), kind == .label && !colorSet {
                    color = parsed
                    colorSet = true
                    tokens.removeFirst()
                } else {
                    throw SkydiveError.message("unexpected drawing argument `\(token)`")
                }
            }
        }

        if kind == .label {
            guard let labelText, !labelText.isEmpty else {
                throw SkydiveError.message("label text is empty")
            }
        }
        if kind == .rect {
            guard points[0].x != points[1].x, points[0].y != points[1].y else {
                throw SkydiveError.message("rect corners must be non-empty")
            }
        }
        if kind == .platter {
            let x1 = min(points[0].x, points[1].x)
            let x2 = max(points[0].x, points[1].x)
            let y1 = min(points[0].y, points[1].y)
            let y2 = max(points[0].y, points[1].y)
            points = [CGPoint(x: x1, y: y1), CGPoint(x: x2, y: y2)]
        }

        return .annotation(Annotation(
            id: id,
            kind: kind,
            points: points,
            color: color,
            fill: fill,
            width: width,
            radius: radius,
            startAngle: startAngle,
            endAngle: endAngle,
            text: labelText,
            fontSize: fontSize,
            fontName: fontName,
            emphasized: emphasized
        ))
    }

    private static func tokenize(_ string: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        for ch in string {
            if ch == "\"" || ch == "'" {
                if quote == ch {
                    quote = nil
                } else if quote == nil {
                    quote = ch
                } else {
                    current.append(ch)
                }
            } else if ch.isWhitespace && quote == nil {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func parsePoint(_ token: String) -> CGPoint? {
        let values = token.split(separator: ",").compactMap { Double($0) }
        guard values.count == 2 else { return nil }
        return CGPoint(x: values[0], y: values[1])
    }

    /// Parses "X,Y" or a packed "X1,Y1,X2,Y2,..." token into points.
    private static func parsePointSequence(_ token: String) -> [CGPoint] {
        let values = token.split(separator: ",").compactMap { Double($0) }
        guard values.count >= 2, values.count % 2 == 0 else { return [] }
        return stride(from: 0, to: values.count, by: 2).map {
            CGPoint(x: values[$0], y: values[$0 + 1])
        }
    }

    private static func styleSize(_ style: String) -> CGFloat? {
        switch style {
        case "largetitle": return 34
        case "title1": return 28
        case "title2": return 24
        case "title3": return 21
        case "headline": return 20
        case "body": return 18
        case "callout": return 17
        case "subheadline": return 16
        case "footnote": return 14
        case "caption1": return 13
        case "caption2": return 12
        default: return nil
        }
    }
}

@MainActor
final class OverlayController {
    private var window: NSWindow?
    private var overlayView: OverlayView?
    private var annotations: [Annotation] = []
    private var mapping = CoordinateMapping(
        imageWidth: 1440,
        imageHeight: 960,
        displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 960)
    )
    private var autoID = 0
    private var hideCursorWorkItem: DispatchWorkItem?

    init() {
        createWindowIfNeeded()
    }

    func updateMapping(_ newMapping: CoordinateMapping) {
        mapping = newMapping
        // The overlay window must live on the display the mapping refers to;
        // otherwise annotations and the model cursor stay behind on the main
        // display while the agent works on a secondary one.
        if let window, let screen = Self.screen(forDisplayFrame: newMapping.displayFrame),
           window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
        overlayView?.mapping = newMapping
        overlayView?.needsDisplay = true
    }

    private static func screen(forDisplayFrame frame: CGRect) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayBounds(CGDirectDisplayID(number.uint32Value)) == frame
        }
    }

    func showCursor(at screenPoint: CGPoint) {
        createWindowIfNeeded()
        hideCursorWorkItem?.cancel()
        // The executor reports global desktop points, but the view draws in
        // window-local coordinates. On a secondary display (origin ≠ 0)
        // the raw point lands outside the view and the cursor vanishes;
        // annotations are unaffected because they use image coordinates.
        overlayView?.cursorPoint = CGPoint(
            x: screenPoint.x - mapping.displayFrame.minX,
            y: screenPoint.y - mapping.displayFrame.minY
        )
        overlayView?.needsDisplay = true
        let item = DispatchWorkItem { [weak self] in
            self?.overlayView?.cursorPoint = nil
            self?.overlayView?.needsDisplay = true
        }
        hideCursorWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: item)
    }

    func hideCursor() {
        hideCursorWorkItem?.cancel()
        hideCursorWorkItem = nil
        overlayView?.cursorPoint = nil
        overlayView?.needsDisplay = true
    }

    func clearAnnotations() {
        annotations.removeAll()
        overlayView?.annotations = []
        overlayView?.needsDisplay = true
    }

    func setStatus(_ text: String?) {
        createWindowIfNeeded()
        overlayView?.statusText = text
        overlayView?.needsDisplay = true
    }

    @discardableResult
    func apply(commands: [String]) -> (applied: Int, errors: [String]) {
        createWindowIfNeeded()
        var applied = 0
        var errors: [String] = []
        for command in commands {
            do {
                let parsed = try DrawingCommandParser.parse(command)
                switch parsed {
                case .clear:
                    annotations.removeAll()
                    applied += 1
                case .remove(let id):
                    let before = annotations.count
                    annotations.removeAll { $0.id == id }
                    if annotations.count == before {
                        errors.append("no drawing with id `\(id)`")
                    } else {
                        applied += 1
                    }
                case .annotation(var annotation):
                    if annotation.id == nil {
                        autoID += 1
                        annotation.id = "d\(autoID)"
                    }
                    // Replacing an id keeps the list deterministic and lets the model update a shape.
                    if let id = annotation.id, let index = annotations.firstIndex(where: { $0.id == id }) {
                        annotations[index] = annotation
                    } else {
                        annotations.append(annotation)
                    }
                    applied += 1
                }
            } catch {
                errors.append("\(command): \(error.localizedDescription)")
            }
        }
        overlayView?.annotations = annotations
        overlayView?.mapping = mapping
        overlayView?.needsDisplay = true
        return (applied, errors)
    }

    private func createWindowIfNeeded() {
        guard window == nil else { return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.frame
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.isReleasedWhenClosed = false
        let view = OverlayView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        view.isFlippedOverride = true
        view.mapping = mapping
        win.contentView = view
        win.orderFrontRegardless()
        window = win
        overlayView = view
    }
}

private final class OverlayView: NSView {
    var annotations: [Annotation] = [] {
        didSet { needsDisplay = true }
    }
    var mapping = CoordinateMapping(
        imageWidth: 1440,
        imageHeight: 960,
        displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 960)
    )
    var cursorPoint: CGPoint?
    var isFlippedOverride = true
    var statusText: String?

    override var isFlipped: Bool { isFlippedOverride }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let scale = mapping.displayFrame.width / max(1, mapping.imageWidth)
        ctx.saveGState()
        // Picture pixels map to top-left based desktop points. The primary display starts at (0,0).
        ctx.scaleBy(x: scale, y: scale)
        for annotation in annotations {
            draw(annotation, in: ctx, scale: scale)
        }
        ctx.restoreGState()
        if let cursorPoint {
            drawCursor(at: cursorPoint, in: ctx)
        }
        if let statusText, !statusText.isEmpty {
            drawStatusPill(statusText)
        }
    }

    private func draw(_ a: Annotation, in ctx: CGContext, scale: CGFloat) {
        let lineWidth = max(1, a.width)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        func stroke(_ path: CGPath, color: NSColor) {
            ctx.addPath(path)
            ctx.setStrokeColor(color.cgColor)
            ctx.strokePath()
        }

        switch a.kind {
        case .line, .arrow:
            guard a.points.count >= 2 else { return }
            let p0 = a.points[0], p1 = a.points[1]
            let path = CGMutablePath()
            path.move(to: p0)
            path.addLine(to: p1)
            stroke(path, color: a.color)
            if a.kind == .arrow {
                let angle = atan2(p1.y - p0.y, p1.x - p0.x)
                let length = max(14, lineWidth * 3.2)
                let spread = CGFloat.pi / 7
                let head = CGMutablePath()
                head.move(to: p1)
                head.addLine(to: CGPoint(x: p1.x - length * cos(angle - spread), y: p1.y - length * sin(angle - spread)))
                head.move(to: p1)
                head.addLine(to: CGPoint(x: p1.x - length * cos(angle + spread), y: p1.y - length * sin(angle + spread)))
                stroke(head, color: a.color)
            }
        case .rect:
            guard a.points.count >= 2 else { return }
            let x1 = min(a.points[0].x, a.points[1].x)
            let x2 = max(a.points[0].x, a.points[1].x)
            let y1 = min(a.points[0].y, a.points[1].y)
            let y2 = max(a.points[0].y, a.points[1].y)
            let rect = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            let path = CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
            if let fill = a.fill {
                ctx.addPath(path)
                ctx.setFillColor(fill.cgColor)
                ctx.fillPath()
            }
            stroke(path, color: a.color)
        case .circle:
            guard a.points.count >= 2 else { return }
            let c = a.points[0], r = a.points[1].x
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            if let fill = a.fill {
                ctx.setFillColor(fill.cgColor)
                ctx.fillEllipse(in: rect)
            }
            ctx.setStrokeColor(a.color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.strokeEllipse(in: rect)
        case .arc:
            guard a.points.count >= 3 else { return }
            let c = a.points[0], r = a.points[1].x
            ctx.setStrokeColor(a.color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.addArc(
                center: c,
                radius: r,
                startAngle: a.startAngle * .pi / 180,
                endAngle: a.endAngle * .pi / 180,
                clockwise: a.endAngle < a.startAngle
            )
            ctx.strokePath()
        case .polyline:
            guard let first = a.points.first else { return }
            let path = CGMutablePath()
            path.move(to: first)
            for point in a.points.dropFirst() { path.addLine(to: point) }
            stroke(path, color: a.color)
        case .platter:
            guard a.points.count >= 2 else { return }
            let x1 = min(a.points[0].x, a.points[1].x)
            let x2 = max(a.points[0].x, a.points[1].x)
            let y1 = min(a.points[0].y, a.points[1].y)
            let y2 = max(a.points[0].y, a.points[1].y)
            let rect = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            let path = CGPath(roundedRect: rect, cornerWidth: a.radius, cornerHeight: a.radius, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor((a.fill ?? a.color).withAlphaComponent(0.92).cgColor)
            ctx.fillPath()
        case .label:
            guard let text = a.text, let anchor = a.points.first else { return }
            drawLabel(text, at: anchor, annotation: a, in: ctx, scale: scale)
        }
    }

    private func drawLabel(_ text: String, at anchor: CGPoint, annotation: Annotation, in ctx: CGContext, scale: CGFloat) {
        let fontSize = max(10, annotation.fontSize)
        let font: NSFont
        if let name = annotation.fontName, let custom = NSFont(name: name, size: fontSize) {
            font = custom
        } else {
            font = NSFont.systemFont(ofSize: fontSize, weight: annotation.emphasized ? .semibold : .medium)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: annotation.color
        ]
        let string = NSAttributedString(string: text, attributes: attrs)
        let textSize = string.size()
        let padX: CGFloat = 12
        let padY: CGFloat = 8
        let safeWidth = max(1, bounds.width / max(0.01, scale))
        let originX = min(max(anchor.x, 4), max(4, safeWidth - textSize.width - padX * 2 - 4))
        let originY = max(4, anchor.y - textSize.height - padY * 2)
        let box = CGRect(x: originX, y: originY, width: textSize.width + padX * 2, height: textSize.height + padY * 2)
        let path = CGPath(roundedRect: box, cornerWidth: min(14, box.height / 2), cornerHeight: min(14, box.height / 2), transform: nil)
        ctx.saveGState()
        // Undo the picture scale for AppKit text drawing, then place it in view coordinates.
        ctx.translateBy(x: box.minX, y: box.minY)
        ctx.scaleBy(x: 1 / scale, y: 1 / scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSColor(calibratedWhite: 0.06, alpha: 0.90).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: box.width * scale, height: box.height * scale), xRadius: min(14, box.height / 2) * scale, yRadius: min(14, box.height / 2) * scale).fill()
        string.draw(at: NSPoint(x: padX * scale, y: padY * scale))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        if annotation.fill != nil {
            ctx.setStrokeColor((annotation.fill ?? annotation.color).cgColor)
            ctx.setLineWidth(2)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    private func drawCursor(at point: CGPoint, in ctx: CGContext) {
        let accent = NSColor.systemBlue
        ctx.saveGState()
        // Soft halo.
        let haloRect = CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36)
        ctx.setFillColor(accent.withAlphaComponent(0.18).cgColor)
        ctx.fillEllipse(in: haloRect)
        ctx.setStrokeColor(accent.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: haloRect)

        // Stylised arrow.
        let s: CGFloat = 1.28
        let path = CGMutablePath()
        path.move(to: CGPoint(x: point.x + 4 * s, y: point.y + 4 * s))
        path.addLine(to: CGPoint(x: point.x + 4 * s, y: point.y + 23 * s))
        path.addLine(to: CGPoint(x: point.x + 9.2 * s, y: point.y + 18 * s))
        path.addLine(to: CGPoint(x: point.x + 13 * s, y: point.y + 27 * s))
        path.addLine(to: CGPoint(x: point.x + 17 * s, y: point.y + 25.2 * s))
        path.addLine(to: CGPoint(x: point.x + 13.2 * s, y: point.y + 16.2 * s))
        path.addLine(to: CGPoint(x: point.x + 20 * s, y: point.y + 16.2 * s))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(accent.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.6)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawStatusPill(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let string = NSAttributedString(string: text, attributes: attrs)
        let size = string.size()
        let pill = NSRect(x: (bounds.width - size.width - 36) / 2, y: 18, width: size.width + 36, height: 36)
        NSColor(calibratedWhite: 0.06, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 18, yRadius: 18).fill()
        string.draw(at: NSPoint(x: pill.minX + 18, y: pill.minY + (36 - size.height) / 2))
    }
}
