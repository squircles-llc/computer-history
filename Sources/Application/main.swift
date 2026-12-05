import AppKit

let application = NSApplication.shared
// When the app only hosts unit tests it must stay inert: no capture, no library access.
let isHostingTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
let delegate: (any NSApplicationDelegate)? = isHostingTests ? nil : AppDelegate()
application.delegate = delegate
application.run()
