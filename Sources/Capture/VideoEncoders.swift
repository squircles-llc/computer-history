import os
import VideoToolbox

/// The Mac's video encoders, and which of them have stopped answering.
///
/// A compression session passes each call on to an encoder outside the app, and waits for it
/// inside the call, for as long as it takes. An encoder can stop answering: its driver or the
/// chip itself is stuck, for every app. So each call is waited for only so long. A call given
/// up on goes on waiting on the thread of its own session, where it holds up nothing else,
/// and while it does, its encoder is given no new movie: the next one is encoded by the
/// processor, and the movies open on it take no more frames (`ChunkWriter.encoderAnswers`). Once the call
/// comes back, the hardware is used again; if it never does, not until the app is opened
/// again. Hardware that stopped twice is not used again until then either, as each time costs
/// the limit and what was captured meanwhile. When the processor's encoder does not answer
/// either, making a movie fails at once.
nonisolated final class VideoEncoders: Sendable {
    enum Kind: Sendable {
        /// The system's own choice: the media engine.
        case hardware
        /// The processor. It costs more energy, and depends on no other part of the Mac.
        case software
    }

    /// An encoder did not answer a call in time, or has an earlier call to answer still.
    struct NotAnswering: Error {}

    /// Time during which the Mac sleeps does not count.
    static let shared = VideoEncoders(clock: SuspendingClock())

    /// How long a call may take. Eight movies ended at once on a busy Mac took 2.2 s, and work
    /// of utility priority can wait several times as long for a processor.
    static let limit: Duration = .seconds(30)
    /// How long it may take while someone waits for it, which raises it.
    static let awaitedLimit: Duration = .seconds(10)

    private enum Progress { case waiting, began(Duration), givenUp, ended }

    private let clock: any Clock<Duration>
    private let elapsed: @Sendable () -> Duration
    private let willCall: @Sendable (Kind) -> Void
    /// How often the hardware may stop answering before it is used no more.
    private static let stopLimit = 2

    private struct Calls {
        /// How many calls that were given up on each encoder has not answered yet.
        var unanswered: [Kind: Int] = [:]
        /// How often the hardware stopped answering. Calls given up on together count once.
        var hardwareStops = 0

        func answers(_ kind: Kind) -> Bool { unanswered[kind, default: 0] == 0 }

        mutating func giveUp(on kind: Kind) {
            if kind == .hardware, answers(kind) { hardwareStops += 1 }
            unanswered[kind, default: 0] += 1
        }
    }

    private let calls = OSAllocatedUnfairLock(initialState: Calls())

    /// - Parameters:
    ///   - clock: Measures the limits; a test gives one it moves itself.
    ///   - willCall: Called before each call, on the thread it waits on; a test gives one that
    ///     does not return, as the call of an encoder that is stuck.
    init(clock: some Clock<Duration>, willCall: @escaping @Sendable (Kind) -> Void = { _ in }) {
        self.clock = clock
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        self.willCall = willCall
    }

    /// The encoder for a new movie.
    func available() throws -> Kind {
        try calls.withLock { calls in
            if calls.answers(.hardware), calls.hardwareStops < Self.stopLimit { return .hardware }
            if calls.answers(.software) { return .software }
            throw NotAnswering()
        }
    }

    /// Whether `encoder` has no earlier call to answer still.
    fileprivate func answers(_ encoder: Kind) -> Bool { calls.withLock { $0.answers(encoder) } }

    /// Makes a call of `encoder` on `thread` and returns what it gives.
    /// - Throws: `NotAnswering` when it takes longer than the limit, and at once when the encoder
    ///   has an earlier call to answer still. A call given up on goes on, and what it gives is
    ///   dropped.
    fileprivate func call<Value: Sendable>(_ encoder: Kind, on thread: QueueTaskExecutor, _ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        guard answers(encoder) else { throw NotAnswering() }
        let progress = OSAllocatedUnfairLock(initialState: Progress.waiting)
        // A task of its own: a caller that is cancelled still waits, as the call goes on.
        let call = Task { [elapsed, calls, willCall] in
            try await thread.run {
                progress.withLock { $0 = .began(elapsed()) }
                defer {
                    let wasGivenUp = progress.withLock { progress in
                        defer { progress = .ended }
                        return if case .givenUp = progress { true } else { false }
                    }
                    if wasGivenUp { calls.withLock { $0.unanswered[encoder, default: 0] -= 1 } }
                }
                willCall(encoder)
                return try body()
            }
        }
        return try await Task { [clock, elapsed, calls] in
            while true {
                do {
                    return try await TimeLimit.run(Self.limit, whenAwaited: Self.awaitedLimit, on: clock) { try await call.value }
                } catch is TimeLimit.Exceeded {
                    // On a busy Mac the thread can get its turn late. That is not the encoder's
                    // fault: only the time since the encoder was asked counts against it.
                    let isGivenUp = progress.withLock { progress in
                        guard case .began(let start) = progress, elapsed() - start >= Self.awaitedLimit else { return false }
                        progress = .givenUp
                        calls.withLock { $0.giveUp(on: encoder) }
                        return true
                    }
                    if isGivenUp { throw NotAnswering() }
                }
            }
        }.value
    }
}

/// A compression session for one movie. Its calls wait on a thread of their own, one at a
/// time, so that an encoder that is stuck holds up no other movie and no sound.
nonisolated final class EncodingSession: Sendable {
    enum Failure: Error, Equatable {
        /// The session could not be made or set up, with VideoToolbox's status.
        case status(OSStatus)
    }

    /// VideoToolbox's sessions can be called from any thread.
    private struct Session: @unchecked Sendable {
        let value: VTCompressionSession
    }

    let encoder: VideoEncoders.Kind
    private let session: Session
    private let encoders: VideoEncoders
    private let thread: QueueTaskExecutor

    init(width: Int, height: Int, properties: @escaping @Sendable () -> [CFString: Any], encoders: VideoEncoders) async throws {
        let encoder = try encoders.available()
        let thread = QueueTaskExecutor(label: "Capture.EncodingSession")
        session = try await encoders.call(encoder, on: thread) {
            let specification: [CFString: Any]? = switch encoder {
            case .hardware: nil
            case .software: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false]
            }
            var made: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: specification as CFDictionary?, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &made
            )
            guard status == noErr, let made else { throw Failure.status(status) }
            let set = VTSessionSetProperties(made, propertyDictionary: properties() as CFDictionary)
            guard set == noErr else {
                VTCompressionSessionInvalidate(made)
                throw Failure.status(set)
            }
            return Session(value: made)
        }
        self.encoder = encoder
        self.encoders = encoders
        self.thread = thread
    }

    deinit { end() }

    /// Whether the session's encoder answers, as far as is known: a call now would not fail at once.
    var encoderAnswers: Bool { encoders.answers(encoder) }

    /// Makes one call of the session.
    func call(_ body: @escaping @Sendable (VTCompressionSession) -> OSStatus) async throws -> OSStatus {
        try await encoders.call(encoder, on: thread) { [session] in body(session.value) }
    }

    /// Ends the session once the call it is in has come back. Does not wait for it.
    func end() {
        Task(executorPreference: thread) { [session] in VTCompressionSessionInvalidate(session.value) }
    }
}
