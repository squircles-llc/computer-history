import Foundation
@testable import App

/// Video encoders that a test can stop: a call of one that is stopped does not return until
/// the encoder is let go on. The others are the Mac's own.
final class TestEncoders: Sendable {
    /// Holds the threads that call a stopped encoder.
    private final class Gate: @unchecked Sendable {
        let condition = NSCondition()
        var stuck: Set<VideoEncoders.Kind> = []
        var calls: [VideoEncoders.Kind: Int] = [:]
        var held = 0

        func pass(_ kind: VideoEncoders.Kind) {
            condition.withLock {
                calls[kind, default: 0] += 1
                guard stuck.contains(kind) else { return }
                held += 1
                while stuck.contains(kind) { condition.wait() }
                held -= 1
            }
        }
    }

    private let gate = Gate()
    /// The clock of the time limits.
    let clock = TestClock()
    let encoders: VideoEncoders

    init() {
        encoders = VideoEncoders(clock: clock) { [gate] in gate.pass($0) }
    }

    func stop(_ kind: VideoEncoders.Kind) {
        gate.condition.withLock { _ = gate.stuck.insert(kind) }
    }

    /// Waits until `count` calls are held, then lets the time pass after which the last is
    /// given up on.
    func giveUp(onCall count: Int = 1, after limit: Duration = VideoEncoders.limit) async throws {
        while gate.condition.withLock({ gate.held < count }) { try await Task.sleep(for: .milliseconds(2)) }
        await clock.advance(by: limit)
    }

    /// Whether a call waits for an encoder that is stopped.
    var isHolding: Bool { gate.condition.withLock { gate.held > 0 } }

    func letGoOn() {
        gate.condition.withLock {
            gate.stuck = []
            gate.condition.broadcast()
        }
    }

    func callCount(_ kind: VideoEncoders.Kind) -> Int {
        gate.condition.withLock { gate.calls[kind, default: 0] }
    }
}
