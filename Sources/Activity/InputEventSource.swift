import Foundation

/// Where the user's input in other apps, and what they copy, comes from.
/// `InputEventMonitor` is the real one.
protocol InputEventSource: AnyObject {
    /// Begins listening. `handler` is called on the main actor with what happened and when.
    func start(handler: @escaping (InputEvent, Date) -> Void)
    /// Event timestamps and the start of each enabled interval are measured in uptime.
    func configure(_ choices: RecordingConfiguration, at uptime: TimeInterval)
    /// Sets the listener up again, if it is listening.
    func restart()
    func stop()
}

extension InputEventSource {
    func configure(_ choices: RecordingConfiguration, at uptime: TimeInterval) {}
}
