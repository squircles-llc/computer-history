import CoreGraphics
import Foundation
import Synchronization

/// Reports the states of the login session that the system itself knows: the screen is
/// locked, the displays are asleep, the Mac is asleep.
nonisolated final class SessionStateSource: StateSource {
    static let screenLockedKind = "screenLocked"
    static let displaysAsleepKind = "displaysAsleep"
    static let asleepKind = "asleep"

    let kinds: Set<String> = [screenLockedKind, displaysAsleepKind, asleepKind]

    /// Whether the displays are asleep. They sleep and wake as one, so this asks whether
    /// every online display is, whichever of them is the main display.
    static var areDisplaysAsleep: Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    /// Whether the screen is locked, as the login session says.
    static var isScreenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private let isScreenLocked: @Sendable () -> Bool
    private let areDisplaysAsleep: @Sendable () -> Bool
    /// Sleep cannot be read while it lasts, so it is kept from the system's announcements.
    private let sleepStart = Mutex<Date?>(nil)

    /// - Parameters:
    ///   - isScreenLocked: Whether the screen is locked now.
    ///   - areDisplaysAsleep: Whether every display sleeps now.
    init(isScreenLocked: @escaping @Sendable () -> Bool, areDisplaysAsleep: @escaping @Sendable () -> Bool) {
        self.isScreenLocked = isScreenLocked
        self.areDisplaysAsleep = areDisplaysAsleep
    }

    func systemWillSleep(at date: Date) {
        sleepStart.withLock { $0 = $0 ?? date }
    }

    func systemDidWake() {
        sleepStart.withLock { $0 = nil }
    }

    func read() async -> [StateReading] {
        var readings: [StateReading] = []
        if isScreenLocked() {
            readings.append(StateReading(kind: Self.screenLockedKind))
        }
        if areDisplaysAsleep() {
            readings.append(StateReading(kind: Self.displaysAsleepKind))
        }
        if let began = sleepStart.withLock({ $0 }) {
            readings.append(StateReading(kind: Self.asleepKind, began: began))
        }
        return readings
    }
}
