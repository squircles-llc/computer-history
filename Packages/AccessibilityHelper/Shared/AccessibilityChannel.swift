import Foundation

/// The messages between the app and its accessibility process, over a pipe each way: each
/// message is four bytes of length and then a binary property list.
nonisolated enum AccessibilityChannel {
    /// The version of the messages. Every message says it, and one of another version is
    /// no message: the app and its accessibility process are built together, and a
    /// process of another build (the app was replaced on disk while it ran) is not
    /// understood in part, with what it does not say taken as said. It changes with
    /// every change of what a message holds.
    static let version = 3

    /// A message says the version it is of.
    protocol Message: Codable, Sendable {
        var version: Int { get }
    }

    struct Request: Message {
        var version = AccessibilityChannel.version
        /// Tells the answer to this question from the answers to others asked meanwhile.
        var number: UInt64
        var question: AccessibilityQuestion
    }

    struct Reply: Message {
        var version = AccessibilityChannel.version
        var number: UInt64
        var outcome: AccessibilityOutcome
    }

    /// What became of a message given to `write`.
    enum Sent: Sendable {
        case sent
        /// The message is longer than `maximumLength`. Nothing of it was written.
        case tooLong
        /// The other side is gone, or did not take the message in time. The pipe may hold a
        /// part of the message, so nothing more can be written to it.
        case failed
    }

    /// No message is longer. The text of a window is cut to fit (`WindowContent.maximumUnitCount`).
    static let maximumLength = 16 << 20

    /// Writes one message.
    /// - Parameter deadline: When the write gives up, for a descriptor that does not block;
    ///   `nil` for one that blocks, which waits for the other side as long as it lives. It is
    ///   a time of the clock that every deadline and timer of the questions goes by, which
    ///   stands still while the Mac sleeps.
    /// - Parameter now: The time of that clock.
    static func write<Message: Encodable>(
        _ message: Message, to descriptor: Int32, before deadline: DispatchTime? = nil, now: () -> DispatchTime = { .now() }
    ) -> Sent {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let body = try? encoder.encode(message), body.count <= maximumLength else { return .tooLong }
        var frame = withUnsafeBytes(of: UInt32(body.count).littleEndian) { Data($0) }
        frame.append(body)
        return frame.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                // Nothing is written after the deadline, also to a pipe that would take it.
                if let deadline, deadline <= now() { return .failed }
                let count = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                if count > 0 {
                    written += count
                } else if count < 0, errno == EINTR {
                    continue
                } else if count < 0, errno == EAGAIN, let deadline {
                    // The pipe is full: wait until the other side has read, but not past the deadline.
                    let now = now()
                    guard deadline > now else { return .failed }
                    var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    let milliseconds = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
                    _ = poll(&waiting, 1, Int32(clamping: max(1, milliseconds)))
                } else {
                    return .failed
                }
            }
            return .sent
        }
    }

    /// Reads one message, waiting for it; `nil` when the other side is gone or sent what is
    /// no message, which a message of another version is.
    static func read<Read: Message>(_ type: Read.Type, from descriptor: Int32) -> Read? {
        guard let head = bytes(4, from: descriptor) else { return nil }
        let length = Int(head.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard length <= maximumLength, let body = bytes(length, from: descriptor) else { return nil }
        guard let message = try? PropertyListDecoder().decode(type, from: body), message.version == version else { return nil }
        return message
    }

    private static func bytes(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data(count: count)
        let isWhole = data.withUnsafeMutableBytes { bytes in
            var read = 0
            while read < count {
                let got = Darwin.read(descriptor, bytes.baseAddress! + read, count - read)
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { return false }
                read += got
            }
            return true
        }
        return isWhole ? data : nil
    }
}
