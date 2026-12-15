import Foundation
import AppKit

@MainActor
func runGUIApplication(arguments: [String]) {
    let config: Config
    do {
        config = try Config.load(requireKey: true)
    } catch {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "SkyDive Clone cannot start"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate(config: config, skipPermissionGuide: arguments.contains("--skip-permission-guide"))
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
    withExtendedLifetime(delegate) {}
}
