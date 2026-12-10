import AppKit

let application = NSApplication.shared
// No field in the app is a form to fill in. Without this, AppKit guesses that a text field
// taking focus may want passwords or contact details and makes a window of the system's
// AutoFill for it; that window is not the app's, and AppKit's own closing of every window
// when the app quits closes it and logs a warning.
UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
// When the app only hosts unit tests it must stay inert: no capture, no library access.
let isHostingTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
let delegate: (any NSApplicationDelegate)? = isHostingTests ? nil : AppDelegate()
application.delegate = delegate
application.run()
