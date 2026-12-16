import Foundation
import AppKit
import SwiftUI
import Combine

final class ComposerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let config: Config
    private let skipPermissionGuide: Bool
    private var controller: SkydiveController!
    private var panel: ComposerPanel!
    private var hostingView: NSHostingView<ComposerView>!
    private var statusItem: NSStatusItem?
    private let hotKeyManager = HotKeyManager()
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitors: [Any] = []
    private var lastEscapeAt = Date.distantPast
    private var resizeScheduled = false
    private var mouseTakeoverOrigin: CGPoint?

    init(config: Config, skipPermissionGuide: Bool) {
        self.config = config
        self.skipPermissionGuide = skipPermissionGuide
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = SkydiveController(config: config, enableOverlay: true)
        buildMainMenu()
        createComposerPanel()
        createStatusItem()
        wireController()
        registerHotKey()
        installEventMonitors()
        showComposer(focus: true)
        if !skipPermissionGuide {
            guidePermissionsIfNeeded()
        }
        if let missing = missingPermissions() {
            controller.permissionWarning = missing
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        for monitor in eventMonitors {
            NSEvent.removeMonitor(monitor)
        }
        eventMonitors.removeAll()
        hotKeyManager.unregister()
        controller?.realtimeVoice.disconnect()
        controller?.voice.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - UI construction

    private func createComposerPanel() {
        let hosting = NSHostingView(rootView: ComposerView(
            controller: controller,
            onClose: { [weak self] in self?.panel.orderOut(nil) },
            onOpenPermissions: { [weak self] in self?.showPermissionGuide() }
        ))
        hosting.frame = NSRect(x: 0, y: 0, width: 700, height: 96)
        hostingView = hosting
        let p = ComposerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = false
        p.becomesKeyOnlyIfNeeded = false
        p.isReleasedWhenClosed = false
        p.contentView = hosting
        panel = p
        refreshPanelSize()
        positionTopCenter()
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "airplane.circle.fill", accessibilityDescription: "SkyDive Clone") {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "S"
            }
            button.toolTip = "SkyDive Clone"
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(makeItem(title: "Show Skydive (⌃Space)", action: #selector(toggleComposerAction)))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "Stop Task", action: #selector(stopTaskAction)))
        menu.addItem(makeItem(title: "Toggle Microphone", action: #selector(toggleMicrophoneAction)))
        menu.addItem(makeItem(title: "Cycle Action Speed", action: #selector(cycleSpeedAction)))
        menu.addItem(makeItem(title: "Clear Annotations", action: #selector(clearAnnotationsAction)))
        menu.addItem(makeItem(title: "New Session", action: #selector(newSessionAction)))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "Permissions…", action: #selector(showPermissionsAction)))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "Quit SkyDive Clone", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private func makeItem(title: String, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About SkyDive Clone", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide SkyDive Clone", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit SkyDive Clone", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let skyItem = NSMenuItem()
        main.addItem(skyItem)
        let skyMenu = NSMenu(title: "Skydive")
        skyItem.submenu = skyMenu
        skyMenu.addItem(makeItem(title: "Show Composer (⌃Space)", action: #selector(toggleComposerAction)))
        skyMenu.addItem(makeItem(title: "Stop Task", action: #selector(stopTaskAction)))
        skyMenu.addItem(makeItem(title: "Toggle Microphone", action: #selector(toggleMicrophoneAction), keyEquivalent: "d"))
        skyMenu.addItem(makeItem(title: "Cycle Action Speed", action: #selector(cycleSpeedAction)))
        skyMenu.addItem(makeItem(title: "Clear Annotations", action: #selector(clearAnnotationsAction)))
        skyMenu.addItem(makeItem(title: "New Session", action: #selector(newSessionAction)))
        skyMenu.addItem(.separator())
        skyMenu.addItem(makeItem(title: "Permissions…", action: #selector(showPermissionsAction)))

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close Composer", action: #selector(closeComposerAction), keyEquivalent: "w").target = self
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    private func wireController() {
        controller.onBusyChanged = { [weak self] busy in
            Task { @MainActor in self?.handleBusyChanged(busy) }
        }
        controller.onTaskFinished = { [weak self] _, _ in
            Task { @MainActor in
                self?.refreshPanelSize()
                if self?.controller.isBusy == false {
                    self?.showComposer(focus: false)
                }
            }
        }
        let resize: (Any) -> Void = { [weak self] _ in
            Task { @MainActor in self?.scheduleResize() }
        }
        controller.$lastAssistantMessage.sink(receiveValue: resize).store(in: &cancellables)
        controller.$permissionWarning.sink(receiveValue: resize).store(in: &cancellables)
        controller.$status.sink(receiveValue: resize).store(in: &cancellables)
        controller.$usageSummary.sink(receiveValue: resize).store(in: &cancellables)
    }

    private func handleBusyChanged(_ busy: Bool) {
        if busy {
            panel.orderOut(nil)
        } else {
            showComposer(focus: false)
        }
    }

    private func scheduleResize() {
        if resizeScheduled { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.resizeScheduled = false
            self?.refreshPanelSize()
        }
    }

    private func refreshPanelSize() {
        guard let panel, let hostingView else { return }
        hostingView.layoutSubtreeIfNeeded()
        let width: CGFloat = 700
        let fitting = hostingView.fittingSize
        let height = max(92, ceil(fitting.height))
        let frame = panel.frame
        if abs(frame.width - width) < 0.5 && abs(frame.height - height) < 0.5 { return }
        let top = frame.maxY
        panel.setFrame(NSRect(x: frame.minX, y: top - height, width: width, height: height), display: true)
        hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        positionTopCenter()
    }

    private func positionTopCenter() {
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - 10
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func showComposer(focus: Bool) {
        refreshPanelSize()
        positionTopCenter()
        panel.orderFrontRegardless()
        if focus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKey()
            focusTextField()
        }
    }

    private func focusTextField() {
        guard let content = panel.contentView else { return }
        if let field = findEditableTextField(in: content) {
            panel.makeFirstResponder(field)
        }
    }

    private func findEditableTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        for subview in view.subviews {
            if let found = findEditableTextField(in: subview) { return found }
        }
        return nil
    }

    // MARK: - Hotkey and monitors

    private func registerHotKey() {
        hotKeyManager.onHotKey = { [weak self] in
            Task { @MainActor in self?.toggleComposerAction() }
        }
        hotKeyManager.register()
    }

    private func installEventMonitors() {
        let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async { _ = self?.handleEscapeKey() }
        }
        if let globalKey { eventMonitors.append(globalKey) }

        let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.handleEscapeKey() == true {
                return nil
            }
            return event
        }
        if let localKey { eventMonitors.append(localKey) }

        let takeoverMask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        let takeover = NSEvent.addGlobalMonitorForEvents(matching: takeoverMask) { [weak self] event in
            guard let self else { return }
            if !self.controller.isBusy {
                self.mouseTakeoverOrigin = nil
                return
            }
            // Never mistake our own injected events for the user taking over.
            if self.controller.executor.isSyntheticEvent(cgEvent: event.cgEvent, eventUptime: event.timestamp) { return }
            // A stray few-pixel mouse drift right after submitting must not
            // kill the task; require a deliberate move first.
            if event.type == .mouseMoved {
                let location = NSEvent.mouseLocation
                if let origin = self.mouseTakeoverOrigin {
                    if hypot(location.x - origin.x, location.y - origin.y) < 12 { return }
                } else {
                    self.mouseTakeoverOrigin = location
                    return
                }
            }
            DispatchQueue.main.async {
                if self.controller.isBusy {
                    self.controller.userTookControl()
                }
            }
        }
        if let takeover { eventMonitors.append(takeover) }
    }

    /// Returns true when two Escape presses happen within one second.
    private func handleEscapeKey() -> Bool {
        let now = Date()
        if now.timeIntervalSince(lastEscapeAt) <= 1.0 {
            lastEscapeAt = .distantPast
            if controller.isBusy || controller.status == .speaking {
                controller.stopTask()
                return true
            }
            return false
        }
        lastEscapeAt = now
        return false
    }

    // MARK: - Permissions

    private func missingPermissions() -> String? {
        var missing: [String] = []
        if !ScreenCaptureService.isPreflightAuthorized { missing.append("Screen Recording") }
        if !ActionExecutor.isAccessibilityTrusted { missing.append("Accessibility") }
        guard !missing.isEmpty else { return nil }
        return "Missing permission: \(missing.joined(separator: " and ")). Open Settings to enable Skydive Clone."
    }

    private func guidePermissionsIfNeeded() {
        let screenOK = ScreenCaptureService.isPreflightAuthorized
        let axOK = ActionExecutor.isAccessibilityTrusted
        if !screenOK { _ = ScreenCaptureService.requestPermission() }
        if !axOK { _ = ActionExecutor.requestAccessibilityPermission(prompt: true) }
        if screenOK && axOK { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.showPermissionGuide()
        }
    }

    private func showPermissionGuide() {
        let alert = NSAlert()
        alert.messageText = "Give Skydive Clone permission to see and control your Mac"
        alert.informativeText = """
        Screen Recording lets the agent see your displays (all of them when SKYDIVE_MULTI_DISPLAY is on, which is the default).
        Accessibility lets it move the pointer, click, scroll, type, and detect your double-Escape stop gesture.
        Microphone is only needed if you want to talk to the agent.

        You may need to quit and reopen Skydive Clone after granting Screen Recording.
        """
        alert.addButton(withTitle: "Screen Recording…")
        alert.addButton(withTitle: "Accessibility…")
        alert.addButton(withTitle: "Microphone…")
        alert.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .alertSecondButtonReturn:
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .alertThirdButtonReturn:
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        default:
            break
        }
    }

    private func openSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Menu actions

    func menuWillOpen(_ menu: NSMenu) {
        guard let items = menu.items.first?.submenu?.items ?? statusItem?.menu?.items else { return }
        for item in items {
            switch item.action {
            case #selector(toggleMicrophoneAction):
                item.title = controller.isMicrophoneOn ? "Mute Microphone" : "Start Voice Input"
            case #selector(cycleSpeedAction):
                item.title = "Action Speed: \(controller.actionSpeed.rawValue.capitalized)"
            default:
                break
            }
        }
    }

    @objc private func toggleComposerAction() {
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showComposer(focus: true)
        }
    }

    @objc private func closeComposerAction() {
        panel.orderOut(nil)
    }

    @objc private func stopTaskAction() {
        controller.stopTask()
    }

    @objc private func toggleMicrophoneAction() {
        controller.toggleMicrophone()
    }

    @objc private func cycleSpeedAction() {
        controller.toggleActionSpeed()
    }

    @objc private func clearAnnotationsAction() {
        controller.clearAnnotations()
    }

    @objc private func newSessionAction() {
        controller.resetSession()
    }

    @objc private func showPermissionsAction() {
        showPermissionGuide()
    }
}
