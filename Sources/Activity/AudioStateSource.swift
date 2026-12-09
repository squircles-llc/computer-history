import CoreAudio
import Foundation

/// Reports which apps are using a microphone or playing sound, and which sound devices
/// are the current input and output. It reads state only; it never opens a device.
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
        // The list of processes is only walked while some device is running.
        let devices = AudioObjectProperty.values(of: system, kAudioHardwarePropertyDevices, as: AudioObjectID.self)
        let isAnyRunning = devices.contains {
            AudioObjectProperty.values(of: $0, kAudioDevicePropertyDeviceIsRunningSomewhere, as: UInt32.self).first ?? 0 != 0
        }
        guard isAnyRunning else { return readings }
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        for process in AudioObjectProperty.values(of: system, kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self) {
            let usesInput = AudioObjectProperty.values(of: process, kAudioProcessPropertyIsRunningInput, as: UInt32.self).first ?? 0 != 0
            let usesOutput = AudioObjectProperty.values(of: process, kAudioProcessPropertyIsRunningOutput, as: UInt32.self).first ?? 0 != 0
            guard usesInput || usesOutput else { continue }
            let pid = AudioObjectProperty.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first ?? 0
            guard pid != ownProcess else { continue }
            let bundleID = AudioObjectProperty.string(of: process, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
            let value = ProcessValue(processName: Self.processName(pid))
            if usesInput {
                readings.append(StateReading(kind: Self.inputUseKind, identifier: bundleID, value: value, bundleID: bundleID))
            }
            if usesOutput {
                readings.append(StateReading(kind: Self.outputUseKind, identifier: bundleID, value: value, bundleID: bundleID))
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
