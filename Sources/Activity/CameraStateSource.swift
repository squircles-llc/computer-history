import CoreMediaIO
import Foundation

/// Reports which cameras are in use. The system does not say by which app.
nonisolated struct CameraStateSource: StateSource {
    static let kind = "cameraInUse"

    let kinds: Set<String> = [kind]

    private struct Value: Encodable {
        let name: String
    }

    func read() async -> [StateReading] {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = Self.address(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == noErr else { return [] }
        return devices.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size).compactMap { device in
            var isRunning: UInt32 = 0
            var runningAddress = Self.address(kCMIODevicePropertyDeviceIsRunningSomewhere)
            var runningUsed: UInt32 = 0
            let status = CMIOObjectGetPropertyData(
                device, &runningAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &runningUsed, &isRunning
            )
            guard status == noErr, isRunning != 0, let uid = Self.string(of: device, kCMIODevicePropertyDeviceUID) else { return nil }
            return StateReading(kind: Self.kind, identifier: uid, value: Value(name: Self.string(of: device, kCMIOObjectPropertyName) ?? ""))
        }
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    private static func string(of object: CMIOObjectID, _ selector: Int) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
