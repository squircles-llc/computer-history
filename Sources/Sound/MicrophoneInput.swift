import CoreAudio

/// Records one microphone through an input procedure on its device. There is no voice
/// processing, so the sound of other apps is left as it is, and nothing is set on the
/// device, so opening it changes nothing for the other apps that use it.
final class MicrophoneInput: MicrophoneRecording {
    let device: MicrophoneDevice
    private let input = AudioDeviceInput(label: "MicrophoneInput")

    init(device: MicrophoneDevice) {
        self.device = device
    }

    /// Starts recording.
    /// - Parameter onInterruption: Called when the device's format changed or it went away,
    ///   after which this input no longer records it.
    func start(sink: @escaping AudioDeviceInput.Sink, onInterruption: @escaping @MainActor () -> Void) throws {
        try input.start(device.id, sink: sink, onChange: onInterruption)
    }

    func stop() {
        input.stop()
    }
}
