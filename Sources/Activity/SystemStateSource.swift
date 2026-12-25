import AppKit
import Carbon
import IOKit.ps
import Synchronization
import SystemConfiguration

/// Reports the slow-changing state of the Mac: its name and system version, its power
/// source, its displays, the keyboard layout and the appearance.
///
/// The displays, the keyboard layout and the appearance belong to the main thread. What it
/// last read of them is kept, and a read answers with that and asks for a new look, which the
/// next read finds.
nonisolated final class SystemStateSource: StateSource {
    static let systemKind = "system"
    static let powerKind = "power"
    static let displayKind = "display"
    static let inputSourceKind = "inputSource"

    let kinds: Set<String> = [systemKind, powerKind, displayKind, inputSourceKind]

    private struct Kept {
        var readings: [StateReading] = []
        var isLookAskedFor = false
    }

    private let kept = Mutex(Kept())

    private struct SystemValue: Encodable {
        let appearance: String
        let computerName: String
        let systemVersion: String
        let timeZone: String
    }

    private struct PowerValue: Encodable {
        let isLowPowerModeEnabled: Bool
        let source: String
    }

    private struct InputSourceValue: Encodable {
        let name: String
    }

    func read() async -> [StateReading] {
        let power = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let powerSource = IOPSGetProvidingPowerSourceType(power).takeUnretainedValue() as String
        let (readings, asks) = kept.withLock { kept in
            defer { kept.isLookAskedFor = true }
            return (kept.readings, !kept.isLookAskedFor)
        }
        if asks { Task { @MainActor in readMainThread() } }
        return readings + [StateReading(kind: Self.powerKind, value: PowerValue(
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled, source: powerSource
        ))]
    }

    @MainActor func readMainThread() {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var readings = [StateReading(kind: Self.systemKind, value: SystemValue(
            appearance: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light",
            computerName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "",
            systemVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            timeZone: TimeZone.current.identifier
        ))]
        for screen in NSScreen.screens {
            guard let number = screen.displayID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { continue }
            readings.append(StateReading(
                kind: Self.displayKind, identifier: CFUUIDCreateString(nil, uuid) as String,
                value: DisplayValue(
                    displayID: number, height: screen.frame.height, isMain: number == CGMainDisplayID(), name: screen.localizedName,
                    scale: screen.backingScaleFactor, width: screen.frame.width, x: screen.frame.minX, y: screen.frame.minY
                )
            ))
        }
        let inputSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        func property(_ key: CFString) -> String? {
            TISGetInputSourceProperty(inputSource, key).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
        }
        if let identifier = property(kTISPropertyInputSourceID) {
            readings.append(StateReading(
                kind: Self.inputSourceKind, identifier: identifier,
                value: InputSourceValue(name: property(kTISPropertyLocalizedName) ?? "")
            ))
        }
        kept.withLock { $0 = Kept(readings: readings) }
    }
}
