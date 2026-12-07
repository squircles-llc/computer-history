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
            guard let device = Self.values(of: system, selector, as: AudioObjectID.self).first, device != kAudioObjectUnknown,
                  let uid = Self.string(of: device, kAudioDevicePropertyDeviceUID) else { continue }
            let transport = Self.values(of: device, kAudioDevicePropertyTransportType, as: UInt32.self).first ?? 0
            readings.append(StateReading(
                kind: Self.deviceKind, identifier: uid,
                value: DeviceValue(
                    name: Self.string(of: device, kAudioObjectPropertyName) ?? "", role: role, transport: Self.fourCharacters(transport)
                )
            ))
        }
        // The list of processes is only walked while some device is running.
        let devices = Self.values(of: system, kAudioHardwarePropertyDevices, as: AudioObjectID.self)
        let isAnyRunning = devices.contains {
            Self.values(of: $0, kAudioDevicePropertyDeviceIsRunningSomewhere, as: UInt32.self).first ?? 0 != 0
        }
        guard isAnyRunning else { return readings }
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        for process in Self.values(of: system, kAudioHardwarePropertyProcessObjectList, as: AudioObjectID.self) {
            let usesInput = Self.values(of: process, kAudioProcessPropertyIsRunningInput, as: UInt32.self).first ?? 0 != 0
            let usesOutput = Self.values(of: process, kAudioProcessPropertyIsRunningOutput, as: UInt32.self).first ?? 0 != 0
            guard usesInput || usesOutput else { continue }
            let pid = Self.values(of: process, kAudioProcessPropertyPID, as: pid_t.self).first ?? 0
            guard pid != ownProcess else { continue }
            let bundleID = Self.string(of: process, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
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

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func values<Value>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector, as type: Value.Type) -> [Value] {
        var address = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<Value>.stride
        return [Value](unsafeUninitializedCapacity: count) { buffer, initialized in
            let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!)
            initialized = status == noErr ? Int(size) / MemoryLayout<Value>.stride : 0
        }
    }

    private static func string(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func fourCharacters(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        return (String(bytes: bytes, encoding: .ascii) ?? "").trimmingCharacters(in: .whitespaces)
    }

    private static func processName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
