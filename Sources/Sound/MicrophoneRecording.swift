/// Records one microphone. `MicrophoneInput` is the real one.
protocol MicrophoneRecording: AnyObject {
    var device: MicrophoneDevice { get }
    /// - Parameter onInterruption: Called when the device's format changed or it went away,
    ///   after which this input no longer records it.
    func start(sink: @escaping AudioDeviceInput.Sink, onInterruption: @escaping @MainActor () -> Void) throws
    func stop()
}
