import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

if !CLI.isCLIMode(arguments) {
    // AppKit's run loop must own the main thread. Running it inside a Swift Task keeps
    // the main actor occupied forever and starves every `Task { @MainActor in ... }`.
    MainActor.assumeIsolated {
        runGUIApplication(arguments: arguments)
    }
    exit(0)
} else {
    Task {
        let code = await CLI.run(arguments: arguments)
        exit(code)
    }
    dispatchMain()
}
