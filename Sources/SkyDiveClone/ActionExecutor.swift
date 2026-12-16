import Foundation
import CoreGraphics
import ApplicationServices

/// Executes the batched actions returned by the Responses `computer` tool.
/// Shared mutable state is guarded by `lock`; CGEvent posting is
/// thread-safe, so the executor may be used from a worker queue.
final class ActionExecutor: @unchecked Sendable {
    private let source = CGEventSource(stateID: .combinedSessionState)
    private let lock = NSLock()
    private var heldKeyCodes: [CGKeyCode: CGEventFlags] = [:]
    private var heldMouseButtons: Set<CGMouseButton> = []
    private var injecting = false
    private var lastInjectionAt = Date.distantPast
    private var lastInjectionUptime: TimeInterval = 0

    /// Marker written into every synthetic event we post (`"SKYD"`).
    /// The takeover monitor used to rely on a 180 ms quiet window measured
    /// at callback-delivery time; when the monitor queue lagged behind the
    /// HID tap, our own `CMD+SPACE`/`type`/`ENTER` batches were misread as
    /// physical user input and the task killed itself. A marker stored in
    /// the event itself is immune to delivery lag.
    static let syntheticMarker: Int64 = 0x534B_5944

    var onCursorMove: ((CGPoint) -> Void)?
    var onCursorHide: (() -> Void)?

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestAccessibilityPermission(prompt: Bool = true) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    /// Used by the takeover monitor to avoid treating our own synthetic events as physical user input.
    func isLikelySyntheticEvent(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return injecting || now.timeIntervalSince(lastInjectionAt) < 0.15
    }

    static func markSynthetic(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
    }

    static func isSynthetic(_ event: CGEvent?) -> Bool {
        guard let event else { return false }
        return event.getIntegerValueField(.eventSourceUserData) == syntheticMarker
    }

    /// Full check for the takeover monitor: true when this event is one of
    /// ours. The marker is authoritative; the timestamp fallback is only a
    /// narrow forward window (events whose marker may not survive
    /// conversion). It must stay small and forward-only: a wide or
    /// backward-looking window swallows real user input for up to a second
    /// after every agent action — exactly when the user may grab control.
    func isSyntheticEvent(cgEvent: CGEvent?, eventUptime: TimeInterval) -> Bool {
        if Self.isSynthetic(cgEvent) { return true }
        lock.lock()
        defer { lock.unlock() }
        if injecting { return true }
        return lastInjectionUptime > 0
            && eventUptime >= lastInjectionUptime
            && eventUptime <= lastInjectionUptime + 0.15
    }

    func execute(
        actions: [[String: Any]],
        mapping: CoordinateMapping,
        speed: ActionSpeed,
        token: CancellationToken,
        trace: (String) -> Void
    ) throws -> Int {
        // Validate before dispatch. A skipped action invalidates everything
        // that was planned on top of it, so only a prefix can have run.
        var checkedAccess = false
        func requireAccess() throws {
            if checkedAccess { return }
            guard ActionExecutor.isAccessibilityTrusted else {
                throw SkydiveError.message("Accessibility permission is missing. Open System Settings → Privacy & Security → Accessibility and enable Skydive Clone.")
            }
            checkedAccess = true
        }
        for (index, action) in actions.enumerated() {
            try token.check()
            let type = (action["type"] as? String ?? "").lowercased()
            trace("[\(index + 1)/\(actions.count)] \(ActionExecutor.summarize(action))")
            func rejected() -> Int {
                trace("Stopped at unsupported or incomplete action \(index + 1): \(type)")
                return index
            }
            switch type {
            case "screenshot":
                continue
            case "wait":
                let ms = firstNumber(in: action, keys: ["ms", "milliseconds", "duration_ms", "duration", "seconds"])
                let value = (action["seconds"] != nil) ? (ms ?? 0.5) * 1000 : (ms ?? 500)
                guard value.isFinite, value >= 0, value < Double(Int.max) else { return rejected() }
                sleepMillisecondsSync(Int(value.rounded()), token: token)
            case "move":
                guard let x = number(action["x"]), let y = number(action["y"]) else { return rejected() }
                try requireAccess()
                let point = mapping.toScreenPoint(x: CGFloat(x), y: CGFloat(y))
                try moveSmooth(to: point, speed: speed, token: token)
            case "click":
                guard let x = number(action["x"]), let y = number(action["y"]) else { return rejected() }
                try requireAccess()
                let point = mapping.toScreenPoint(x: CGFloat(x), y: CGFloat(y))
                let button = mouseButton(action["button"] as? String ?? "left")
                let flags = modifierFlags(action["keys"])
                try moveSmooth(to: point, speed: speed, token: token)
                click(at: point, button: button, flags: flags, count: 1, token: token)
            case "double_click":
                guard let x = number(action["x"]), let y = number(action["y"]) else { return rejected() }
                try requireAccess()
                let point = mapping.toScreenPoint(x: CGFloat(x), y: CGFloat(y))
                let button = mouseButton(action["button"] as? String ?? "left")
                let flags = modifierFlags(action["keys"])
                try moveSmooth(to: point, speed: speed, token: token)
                click(at: point, button: button, flags: flags, count: 2, token: token)
            case "drag":
                let points = parsePath(action["path"])
                guard points.count >= 2, points.count == (action["path"] as? [Any])?.count else { return rejected() }
                try requireAccess()
                let screenPoints = points.map { mapping.toScreenPoint(x: CGFloat($0.0), y: CGFloat($0.1)) }
                let button = mouseButton(action["button"] as? String ?? "left")
                let flags = modifierFlags(action["keys"])
                try drag(through: screenPoints, button: button, flags: flags, speed: speed, token: token)
            case "scroll":
                let scrollY = firstNumber(in: action, keys: ["scroll_y", "scrollY", "delta_y", "deltaY", "dy"]) ?? 0
                let scrollX = firstNumber(in: action, keys: ["scroll_x", "scrollX", "delta_x", "deltaX", "dx"]) ?? 0
                guard scrollX != 0 || scrollY != 0,
                      max(abs(scrollX), abs(scrollY)) <= Double(Int32.max) else { return rejected() }
                try requireAccess()
                if action["x"] != nil || action["y"] != nil {
                    guard let x = number(action["x"]), let y = number(action["y"]) else { return rejected() }
                    let point = mapping.toScreenPoint(x: CGFloat(x), y: CGFloat(y))
                    try moveSmooth(to: point, speed: speed, token: token)
                }
                scroll(deltaX: scrollX, deltaY: scrollY, token: token)
            case "keypress", "key":
                let keys = stringArray(action["keys"])
                guard let normalized = KeyboardMap.normalize(keys: keys) else {
                    trace("Unsupported key combination: \(keys)")
                    return rejected()
                }
                try requireAccess()
                pressModifierFlags(normalized.flags)
                usleep(16_000)
                sendKey(keyCode: normalized.keyCode, down: true, flags: normalized.flags)
                usleep(18_000)
                sendKey(keyCode: normalized.keyCode, down: false, flags: normalized.flags)
                usleep(16_000)
                releaseModifierFlags(normalized.flags)
            case "type":
                guard let text = action["text"] as? String, !text.isEmpty else { return rejected() }
                try requireAccess()
                typeText(text, token: token)
            default:
                return rejected()
            }
        }
        return actions.count
    }

    /// Releases every key or mouse button that might have been left down by a cancelled task.
    func releaseAll() {
        lock.lock()
        let keys = heldKeyCodes
        let buttons = heldMouseButtons
        heldKeyCodes.removeAll()
        heldMouseButtons.removeAll()
        lock.unlock()
        for (code, flags) in keys {
            sendKey(keyCode: code, down: false, flags: flags)
        }
        for button in buttons {
            let point = CGEvent(source: nil)?.location ?? .zero
            let type = mouseEventType(button: button, down: false, dragged: false)
            if let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) {
                event.flags = []
                post(event)
            }
        }
        if let event = CGEvent(source: source) {
            event.type = .flagsChanged
            event.flags = []
            post(event)
        }
    }

    static func summarize(_ action: [String: Any]) -> String {
        let type = (action["type"] as? String ?? "?").lowercased()
        switch type {
        case "screenshot":
            return "screenshot"
        case "wait":
            return "wait"
        case "move":
            return "move (\(format(action["x"])), \(format(action["y"])))"
        case "click", "double_click":
            let button = action["button"] as? String ?? "left"
            return "\(type) \(button) at (\(format(action["x"])), \(format(action["y"])))"
        case "drag":
            return "drag path"
        case "scroll":
            let sy = action["scroll_y"] ?? action["scrollY"] ?? action["dy"] ?? 0
            let sx = action["scroll_x"] ?? action["scrollX"] ?? action["dx"] ?? 0
            return "scroll dx=\(format(sx)) dy=\(format(sy))"
        case "keypress", "key":
            let keys = (action["keys"] as? [String]) ?? []
            return "key \(keys.joined(separator: "+"))"
        case "type":
            let text = action["text"] as? String ?? ""
            return "type \"\(text.prefix(80))\""
        default:
            return type
        }
    }

    // MARK: - Mouse

    private func moveSmooth(to point: CGPoint, speed: ActionSpeed, token: CancellationToken) throws {
        let start = CGEvent(source: nil)?.location ?? point
        let distance = hypot(point.x - start.x, point.y - start.y)
        if distance < 1.5 {
            postMouse(.mouseMoved, at: point, button: .left)
            reportCursor(point)
            return
        }
        let duration = min(1.1, max(0.04, distance / speed.pointsPerSecond))
        let steps = max(3, min(90, Int(duration * 60.0)))
        for step in 1...steps {
            try token.check()
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            let p = CGPoint(
                x: start.x + (point.x - start.x) * eased,
                y: start.y + (point.y - start.y) * eased
            )
            postMouse(.mouseMoved, at: p, button: .left)
            reportCursor(p)
            usleep(useconds_t(max(1, Int(duration * 1_000_000 / Double(steps)))))
        }
        postMouse(.mouseMoved, at: point, button: .left)
        reportCursor(point)
    }

    private func click(at point: CGPoint, button: CGMouseButton, flags: CGEventFlags, count: Int, token: CancellationToken) {
        for clickIndex in 1...count {
            try? token.check()
            postMouse(mouseEventType(button: button, down: true, dragged: false), at: point, button: button, flags: flags, clickState: Int64(clickIndex))
            usleep(22_000)
            postMouse(mouseEventType(button: button, down: false, dragged: false), at: point, button: button, flags: flags, clickState: Int64(clickIndex))
            if clickIndex < count { usleep(55_000) }
        }
        reportCursor(point)
    }

    private func drag(
        through points: [CGPoint],
        button: CGMouseButton,
        flags: CGEventFlags,
        speed: ActionSpeed,
        token: CancellationToken
    ) throws {
        guard let first = points.first, points.count >= 2 else { return }
        try moveSmooth(to: first, speed: speed, token: token)
        postMouse(mouseEventType(button: button, down: true, dragged: false), at: first, button: button, flags: flags)
        lock.lock()
        heldMouseButtons.insert(button)
        lock.unlock()
        defer {
            postMouse(mouseEventType(button: button, down: false, dragged: false), at: points.last ?? first, button: button, flags: flags)
            lock.lock()
            heldMouseButtons.remove(button)
            lock.unlock()
        }
        var previous = first
        for target in points.dropFirst() {
            try token.check()
            let distance = hypot(target.x - previous.x, target.y - previous.y)
            let steps = max(4, min(40, Int(distance / 18.0)))
            for step in 1...steps {
                try token.check()
                let t = CGFloat(step) / CGFloat(steps)
                let p = CGPoint(x: previous.x + (target.x - previous.x) * t, y: previous.y + (target.y - previous.y) * t)
                postMouse(mouseEventType(button: button, down: true, dragged: true), at: p, button: button, flags: flags)
                reportCursor(p)
                usleep(8_000)
            }
            previous = target
        }
    }

    private func scroll(deltaX: Double, deltaY: Double, token: CancellationToken) {
        let point = CGEvent(source: nil)?.location ?? .zero
        let steps = max(1, min(8, Int(max(abs(deltaX), abs(deltaY)) / 120.0)))
        for _ in 0..<steps {
            if token.isCancelled { return }
            guard let event = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32((-deltaY / Double(steps)).rounded()),
                wheel2: Int32((-deltaX / Double(steps)).rounded()),
                wheel3: 0
            ) else { continue }
            event.location = point
            post(event)
            usleep(12_000)
        }
    }

    private func postMouse(
        _ type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        flags: CGEventFlags = [],
        clickState: Int64 = 1
    ) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.flags = flags
        if type == .leftMouseDown || type == .leftMouseUp || type == .rightMouseDown || type == .rightMouseUp ||
            type == .otherMouseDown || type == .otherMouseUp {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        post(event)
    }

    private func mouseEventType(button: CGMouseButton, down: Bool, dragged: Bool) -> CGEventType {
        switch button {
        case .left: return dragged ? .leftMouseDragged : (down ? .leftMouseDown : .leftMouseUp)
        case .right: return dragged ? .rightMouseDragged : (down ? .rightMouseDown : .rightMouseUp)
        case .center: return dragged ? .otherMouseDragged : (down ? .otherMouseDown : .otherMouseUp)
        default: return dragged ? .otherMouseDragged : (down ? .otherMouseDown : .otherMouseUp)
        }
    }

    private func mouseButton(_ raw: String) -> CGMouseButton {
        switch raw.lowercased() {
        case "right": return .right
        case "middle", "center", "wheel": return .center
        default: return .left
        }
    }

    // MARK: - Keyboard

    private func sendKey(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
        event.flags = flags
        post(event)
        if down {
            lock.lock()
            heldKeyCodes[keyCode] = flags
            lock.unlock()
        } else {
            lock.lock()
            heldKeyCodes.removeValue(forKey: keyCode)
            lock.unlock()
        }
    }

    private func typeText(_ text: String, token: CancellationToken) {
        var index = text.startIndex
        while index < text.endIndex {
            if token.isCancelled { return }
            let end = text.index(index, offsetBy: 16, limitedBy: text.endIndex) ?? text.endIndex
            let chunk = String(text[index..<end])
            var utf16 = Array(chunk.utf16)
            guard !utf16.isEmpty else {
                index = end
                continue
            }
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.flags = []
                post(down)
            }
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.flags = []
                post(up)
            }
            usleep(10_000)
            index = end
        }
    }

    private func post(_ event: CGEvent) {
        Self.markSynthetic(event)
        lock.lock()
        injecting = true
        lastInjectionAt = Date()
        lastInjectionUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        event.post(tap: .cghidEventTap)
        lock.lock()
        injecting = false
        lastInjectionAt = Date()
        lastInjectionUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    private func pressModifierFlags(_ flags: CGEventFlags) {
        var current: CGEventFlags = []
        for (flag, keyCode) in Self.modifierDefinitions where flags.contains(flag) {
            current.insert(flag)
            postFlagsChanged(keyCode: keyCode, flags: current)
            usleep(12_000)
        }
    }

    private func releaseModifierFlags(_ flags: CGEventFlags) {
        var current = flags
        for (flag, keyCode) in Self.modifierDefinitions.reversed() where flags.contains(flag) {
            current.remove(flag)
            postFlagsChanged(keyCode: keyCode, flags: current)
            usleep(8_000)
        }
    }

    private func postFlagsChanged(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else { return }
        event.type = .flagsChanged
        event.flags = flags
        post(event)
    }

    private static let modifierDefinitions: [(CGEventFlags, CGKeyCode)] = [
        (.maskCommand, 55),
        (.maskControl, 59),
        (.maskAlternate, 58),
        (.maskShift, 56)
    ]

    private func reportCursor(_ point: CGPoint) {
        if let onCursorMove {
            DispatchQueue.main.async { onCursorMove(point) }
        }
    }

    // MARK: - Action parsing helpers

    private func modifierFlags(_ raw: Any?) -> CGEventFlags {
        var flags: CGEventFlags = []
        for key in stringArray(raw) {
            if let flag = KeyboardMap.modifierFlags(for: key) {
                flags.insert(flag)
            }
        }
        return flags
    }

    private func parsePath(_ raw: Any?) -> [(Double, Double)] {
        guard let raw = raw as? [Any] else { return [] }
        var result: [(Double, Double)] = []
        for item in raw {
            if let pair = item as? [Any], pair.count >= 2,
               let x = number(pair[0]), let y = number(pair[1]) {
                result.append((x, y))
            } else if let dict = item as? [String: Any],
                      let x = number(dict["x"]), let y = number(dict["y"]) {
                result.append((x, y))
            }
        }
        return result
    }

    private func number(_ raw: Any?) -> Double? {
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let value = raw as? Int { return Double(value) }
        if let value = raw as? NSNumber { return value.doubleValue }
        if let text = raw as? String, let value = Double(text), value.isFinite { return value }
        return nil
    }

    private func firstNumber(in action: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let value = number(action[key]) { return value }
        }
        return nil
    }

    private func stringArray(_ raw: Any?) -> [String] {
        if let array = raw as? [String] { return array }
        if let array = raw as? [Any] { return array.compactMap { $0 as? String } }
        if let single = raw as? String, !single.isEmpty {
            if single.contains("+") {
                return single.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
            }
            return [single]
        }
        return []
    }

    private static func format(_ raw: Any?) -> String {
        if let value = raw as? NSNumber { return String(format: "%.0f", value.doubleValue) }
        if let value = raw as? Double { return String(format: "%.0f", value) }
        if let value = raw as? Int { return "\(value)" }
        return "\(raw ?? "?")"
    }
}
