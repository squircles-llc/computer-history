import Foundation
import IOKit

/// What tells this Mac from any other: the identifier of its hardware. Its name is not
/// part of it, since a name can change and two Macs can share one.
nonisolated struct DeviceIdentity: Sendable, Equatable {
    let identifier: String
    let model: String

    static var current: DeviceIdentity {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let uuid = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return DeviceIdentity(
            identifier: uuid ?? "unknown",
            model: String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        )
    }
}
