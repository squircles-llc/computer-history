import CoreAudio
import Foundation
import Synchronization

/// Reports which apps are using a microphone or playing sound, and which sound devices
/// are the current input and output. It reads state only; it never opens a device.
///
/// A span of use is about the process Core Audio names: its identifier is the process's
/// bundle identifier, and its value the process's name and, under `bundleID`, the app it
/// works for (`ResponsibleApp`), when it works for one. For a web page in Safari the
/// process is WebKit's, `com.apple.WebKit.GPU`, and the app Safari.
///
/// Sound that an app sends to an AirPlay receiver does not pass through a local device and
/// is not reported here.
///
/// That a microphone begins or stops to be used is announced: Core Audio says when an input
/// device begins or stops running for any process (`kAudioDevicePropertyDeviceIsRunningSomewhere`),
/// within about 10 ms. A second app on a device that already runs is not announced, and is
/// found by the log's regular reads.
nonisolated final class AudioStateSource: StateSource {
    static let inputUseKind = "audioInputInUse"
    static let outputUseKind = "audioOutputInUse"
    static let deviceKind = "audioDevice"

    let kinds: Set<String> = [inputUseKind, outputUseKind, deviceKind]

    private struct DeviceValue: Encodable {
        let name: String
        let role: String
        let transport: String
    }

    private struct ProcessValue: Encodable {
        let processName: String
        /// The app the process works for.
        let bundleID: String?
    }

    /// A removed device has taken its listeners with it. Asking Core Audio to
    /// remove one after that reports an unknown object. Keep subscriptions on
    /// unchanged inputs and stop only those whose device still exists.
    struct InputListeners {
        typealias Stop = @Sendable () -> Void
        private var stops: [AudioObjectID: Stop] = [:]

        mutating func update(devices: Set<AudioObjectID>, inputs: Set<AudioObjectID>, listen: (AudioObjectID) -> Stop?) -> [Stop] {
            var removed: [Stop] = []
            for id in stops.keys where !inputs.contains(id) {
                if let stop = stops.removeValue(forKey: id), devices.contains(id) { removed.append(stop) }
            }
            for id in inputs where stops[id] == nil { stops[id] = listen(id) }
            return removed
        }
    }

    /// The ways to stop listening: to the list of devices, and to each input device.
    private struct Listeners {
        var devices: (@Sendable () -> Void)?
        var inputs = InputListeners()
        var isListening = false
    }

    private let listeners = Mutex(Listeners())
    private let queue = DispatchQueue(label: "AudioStateSource")

    func startListening(announcing announce: @escaping @Sendable (Set<String>) -> Void) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let stop = Self.listen(to: system, kAudioHardwarePropertyDevices, on: queue) { [weak self] in
            self?.listenToInputDevices(announcing: announce)
            announce([Self.inputUseKind])
        }
        listeners.withLock {
            $0.devices = stop
            $0.isListening = true
        }
        listenToInputDevices(announcing: announce)
    }

    func stopListening() {
        let devices = Self.devices()
        let stops = listeners.withLock { listeners in
            defer { listeners = Listeners() }
            return [listeners.devices].compactMap { $0 } + listeners.inputs.update(devices: devices, inputs: []) { _ in nil }
        }
        for stop in stops { stop() }
    }

    private static func devices() -> Set<AudioObjectID> {
        Set(AudioObjectProperty.values(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, as: AudioObjectID.self))
    }

    private func listenToInputDevices(announcing announce: @escaping @Sendable (Set<String>) -> Void) {
        let devices = Self.devices()
        let inputs = devices.filter {
            !AudioObjectProperty.values(of: $0, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput, as: AudioStreamID.self).isEmpty
        }
        let stops = listeners.withLock { listeners -> [InputListeners.Stop] in
            guard listeners.isListening else { return [] }
            return listeners.inputs.update(devices: devices, inputs: inputs) { device in
                Self.listen(to: device, kAudioDevicePropertyDeviceIsRunningSomewhere, on: queue) { announce([Self.inputUseKind]) }
            }
        }
        for stop in stops { stop() }
    }

    /// Calls `action` on `queue` whenever a property of an object changes. Returns the way to
    /// stop, or `nil` when it cannot be listened to.
    private static func listen(
        to object: AudioObjectID, _ selector: AudioObjectPropertySelector, on queue: DispatchQueue, action: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void)? {
        var address = AudioObjectProperty.address(selector)
        let block: @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = { _, _ in action() }
        let listener: AudioObjectPropertyListenerBlock = block
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, listener) == noErr else { return nil }
        // Removing takes the same block that was added.
        nonisolated(unsafe) let added = listener
        return {
            var address = AudioObjectProperty.address(selector)
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, added)
        }
    }

    func read() async -> [StateReading] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var readings: [StateReading] = []
        for (role, selector) in [("input", kAudioHardwarePropertyDefaultInputDevice), ("output", kAudioHardwarePropertyDefaultOutputDevice)] {
            guard let device = AudioObjectProperty.values(of: system, selector, as: AudioObjectID.self).first, device != kAudioObjectUnknown,
                  let uid = AudioObjectProperty.string(of: device, kAudioDevicePropertyDeviceUID) else { continue }
            let transport = AudioObjectProperty.values(of: device, kAudioDevicePropertyTransportType, as: UInt32.self).first ?? 0
            readings.append(StateReading(
                kind: Self.deviceKind, identifier: uid,
                value: DeviceValue(
                    name: AudioObjectProperty.string(of: device, kAudioObjectPropertyName) ?? "", role: role,
                    transport: AudioObjectProperty.fourCharacters(transport)
                )
            ))
        }
        for use in AudioProcess.inUse() {
            let app = use.owner.app?.bundleID
            let value = ProcessValue(processName: Self.processName(use.owner.processID ?? 0), bundleID: app)
            if use.usesInput {
                readings.append(StateReading(kind: Self.inputUseKind, identifier: use.owner.bundleID, value: value, bundleID: app))
            }
            if use.usesOutput {
                readings.append(StateReading(kind: Self.outputUseKind, identifier: use.owner.bundleID, value: value, bundleID: app))
            }
        }
        return readings
    }

    private static func processName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
