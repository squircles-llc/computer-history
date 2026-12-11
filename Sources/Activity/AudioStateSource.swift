import CoreAudio
import Foundation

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
nonisolated struct AudioStateSource: StateSource {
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
