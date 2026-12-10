import AppKit

// Started with `mcp`, the executable is an agent's server and passes its messages to the
// running app; it is not the app.
if CommandLine.arguments.dropFirst().first == AgentRelay.argument {
    exit(AgentRelay.run())
}

let application = NSApplication.shared
// When the app only hosts unit tests it must stay inert: no capture, no library access.
let isHostingTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
let delegate: (any NSApplicationDelegate)? = isHostingTests ? nil : AppDelegate()
application.delegate = delegate
application.run()
