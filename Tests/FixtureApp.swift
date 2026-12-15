import AppKit

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class DragPadView: NSView {
    var onDrag: ((CGFloat, CGFloat) -> Void)?
    var onEvent: ((String) -> Void)?
    private var lastPoint: NSPoint?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(calibratedRed: 0.90, green: 0.93, blue: 1.0, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10).fill()
        NSColor.systemBlue.withAlphaComponent(0.35).setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        path.lineWidth = 2
        path.stroke()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.systemBlue
        ]
        let text = NSAttributedString(string: "Drag pad", attributes: attrs)
        text.draw(at: NSPoint(x: 70, y: 19))
    }

    override func mouseDown(with event: NSEvent) {
        lastPoint = convert(event.locationInWindow, from: nil)
        onEvent?("down")
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let lastPoint {
            onDrag?(point.x - lastPoint.x, point.y - lastPoint.y)
        }
        lastPoint = point
        onEvent?("drag")
    }

    override func mouseUp(with event: NSEvent) {
        lastPoint = nil
        onEvent?("up")
    }
}

final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private let revealButton = NSButton(title: "Reveal pickup code", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save note", target: nil, action: nil)
    private let noteField = NSTextField()
    private let codeLabel = NSTextField(labelWithString: "Code hidden")
    private let statusLabel = NSTextField(labelWithString: "Status: idle")
    private var revealed = false
    private var savedText = ""
    private var saveCount = 0
    private var scrollView: NSScrollView!
    private var dragTotalX: CGFloat = 0
    private var dragTotalY: CGFloat = 0
    private var padEvents: [String] = []
    private var keyEvents: [String] = []

    private var statePath: String {
        ProcessInfo.processInfo.environment["SKYDIVE_FIXTURE_STATE"] ?? "/tmp/skydive-fixture-state.json"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        appMenuItem.submenu = NSMenu()
        appMenuItem.submenu?.addItem(withTitle: "Quit Skydive Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = mainMenu

        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: 760, height: 420)
        let origin = NSPoint(x: screenFrame.midX - size.width / 2, y: screenFrame.midY - size.height / 2 + 40)
        window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Skydive Fixture"
        window.level = .floating
        window.isReleasedWhenClosed = false
        let content = FlippedView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(calibratedRed: 0.97, green: 0.97, blue: 1.0, alpha: 1).cgColor
        window.contentView = content

        let title = NSTextField(labelWithString: "Skydive Fixture")
        title.frame = NSRect(x: 32, y: 26, width: 680, height: 38)
        title.font = NSFont.systemFont(ofSize: 30, weight: .bold)
        content.addSubview(title)

        let subtitle = NSTextField(labelWithString: "Synthetic local target for verifying clicks, typing, and shortcuts.")
        subtitle.frame = NSRect(x: 32, y: 68, width: 690, height: 24)
        subtitle.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        subtitle.textColor = .secondaryLabelColor
        content.addSubview(subtitle)

        revealButton.frame = NSRect(x: 32, y: 126, width: 270, height: 56)
        revealButton.bezelStyle = .rounded
        revealButton.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        revealButton.target = self
        revealButton.action = #selector(revealCode)
        content.addSubview(revealButton)

        codeLabel.frame = NSRect(x: 326, y: 126, width: 390, height: 56)
        codeLabel.font = NSFont.systemFont(ofSize: 26, weight: .bold)
        codeLabel.textColor = .systemGray
        content.addSubview(codeLabel)

        let noteLabel = NSTextField(labelWithString: "Note")
        noteLabel.frame = NSRect(x: 32, y: 232, width: 80, height: 26)
        noteLabel.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        content.addSubview(noteLabel)

        noteField.frame = NSRect(x: 112, y: 226, width: 360, height: 34)
        noteField.placeholderString = "Type a note"
        noteField.font = NSFont.systemFont(ofSize: 17, weight: .regular)
        content.addSubview(noteField)

        saveButton.frame = NSRect(x: 492, y: 220, width: 170, height: 46)
        saveButton.bezelStyle = .rounded
        saveButton.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        saveButton.target = self
        saveButton.action = #selector(saveNote)
        content.addSubview(saveButton)

        statusLabel.frame = NSRect(x: 32, y: 314, width: 690, height: 30)
        statusLabel.font = NSFont.systemFont(ofSize: 17, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        content.addSubview(statusLabel)

        scrollView = NSScrollView(frame: NSRect(x: 32, y: 340, width: 360, height: 60))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .white
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: 320, height: 480))
        for index in 0..<8 {
            let label = NSTextField(labelWithString: "Scroll row \(index + 1)")
            label.frame = NSRect(x: 12, y: CGFloat(index * 60 + 18), width: 260, height: 24)
            label.font = NSFont.systemFont(ofSize: 15, weight: .regular)
            doc.addSubview(label)
        }
        scrollView.documentView = doc
        content.addSubview(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        let pad = DragPadView(frame: NSRect(x: 420, y: 340, width: 230, height: 60))
        pad.onDrag = { [weak self] dx, dy in
            self?.dragTotalX += dx
            self?.dragTotalY += dy
        }
        pad.onEvent = { [weak self] event in
            guard let self else { return }
            if self.padEvents.count < 80 { self.padEvents.append(event) }
            self.writeState()
        }
        content.addSubview(pad)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fieldTextChanged),
            name: NSControl.textDidChangeNotification,
            object: noteField
        )
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.keyEvents.count < 120 {
                self.keyEvents.append("keyCode=\(event.keyCode) chars=[\(event.characters ?? "")] ignoring=[\(event.charactersIgnoringModifiers ?? "")]")
                self.writeState()
            }
            return event
        }
        writeState()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
    }

    @objc private func revealCode() {
        revealed = true
        codeLabel.stringValue = "Pickup code: 7319"
        codeLabel.textColor = .systemGreen
        statusLabel.stringValue = "Status: code revealed"
        writeState()
    }

    @objc private func saveNote() {
        savedText = noteField.stringValue
        saveCount += 1
        statusLabel.stringValue = "Saved: \(savedText)"
        writeState()
    }

    @objc private func scrollChanged() {
        writeState()
    }

    @objc private func fieldTextChanged() {
        writeState()
    }

    private func writeState() {
        let state: [String: Any] = [
            "revealed": revealed,
            "fieldText": noteField.stringValue,
            "savedText": savedText,
            "saveCount": saveCount,
            "keyEvents": keyEvents,
            "scrollY": scrollView?.contentView.bounds.origin.y ?? 0,
            "dragTotalX": dragTotalX,
            "dragTotalY": dragTotalY,
            "padEvents": padEvents
        ]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

let app = NSApplication.shared
let delegate = FixtureDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
