import Foundation
import OSLog

/// Plays the recorded sound under the timeline's playhead: at its own speed while the
/// timeline rests, and as fast as the playhead passes over it, forward or backward, while
/// the user moves the timeline, without a change of pitch (`TimeStretcher`).
///
/// The player makes the sound a little ahead of where it is heard (`lead`) and gives it to
/// its output in pieces of one hop. The sound's blocks are read as the playhead nears them
/// and a few are kept.
actor SoundPlayer {
    /// How much sound waits in the output: enough to outlast a late turn of the loop, and
    /// no more, since a movement of the timeline is heard only after it.
    static let lead: TimeInterval = 0.1
    /// How long after the user's last movement of the playhead the sound goes on by itself.
    static let restDelay: Duration = .milliseconds(150)
    /// The blocks kept on either side of the one played.
    private static let keptBlocks = 2

    private let source: any PlaybackSource
    private let output: any SoundOutput
    private var stretcher = TimeStretcher(sampleRate: SoundTrack.sampleRate)
    private var follower: PlayheadFollower?
    /// The blocks read; `nil` inside for a block with nothing to hear.
    private var blocks: [Int: [Float]?] = [:]
    /// The blocks being read ahead of the sound.
    private var blocksInReading: Set<Int> = []
    private var lastScrub: ContinuousClock.Instant?
    private var isFilling = false
    private var loop: Task<Void, Never>?
    private let commands: AsyncStream<Command>.Continuation
    private let logger = Logger(subsystem: "Playback", category: "SoundPlayer")

    /// What the timeline asks of the player. Each carries the moment under the playhead
    /// and the moment at which playing stops: the end of the recording the playhead is in.
    enum Command: Sendable {
        /// Play from a moment on, at the sound's own speed.
        case start(at: Date, limit: Date)
        /// The user moved the playhead to a moment by scrolling or dragging: the sound
        /// passes as the playhead does, then goes on from where it is left.
        case scrub(to: Date, limit: Date)
        /// The playhead went to a moment at once: the sound goes on from there.
        case seek(to: Date, limit: Date)
        case stop
        /// What the source gives has changed (the apps excluded): what was read is read again.
        case sourceDidChange
    }

    init(source: any PlaybackSource, output: any SoundOutput) {
        self.source = source
        self.output = output
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .userInitiated) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Has a command performed after those sent before.
    nonisolated func send(_ command: Command) {
        commands.yield(command)
    }

    func perform(_ command: Command) {
        switch command {
        case .start(let date, let limit): start(at: date, limit: limit)
        case .scrub(let date, let limit):
            follower?.limit = PlaybackTime.sample(at: limit)
            follower?.scrub(to: PlaybackTime.sample(at: date))
            lastScrub = .now
        case .seek(let date, let limit):
            follower?.limit = PlaybackTime.sample(at: limit)
            follower?.seek(to: PlaybackTime.sample(at: date))
            lastScrub = nil
        case .stop: stop()
        case .sourceDidChange: blocks = [:]
        }
    }

    private func start(at date: Date, limit: Date) {
        follower = PlayheadFollower(
            sampleRate: SoundTrack.sampleRate, position: PlaybackTime.sample(at: date), limit: PlaybackTime.sample(at: limit)
        )
        guard loop == nil else { return }
        do {
            try output.start()
        } catch {
            logger.error("Could not start the sound output: \(error.localizedDescription)")
            follower = nil
            return
        }
        loop = Task(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                await self?.fill()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func stop() {
        loop?.cancel()
        loop = nil
        guard follower != nil else { return }
        follower = nil
        output.stop()
        _ = stretcher.next(at: nil) { _, count in [Float](repeating: 0, count: count) }
        blocks = [:]
    }

    /// The moment being heard while the sound goes on by itself; `nil` while it follows the
    /// user's movement, is stopped, or has reached its limit.
    var playingDate: Date? {
        guard let follower, !follower.isScrubbing, follower.rate > 0 else { return nil }
        return PlaybackTime.date(ofSample: follower.position - Double(output.waitingSampleCount))
    }

    /// Makes sound until `lead` seconds of it wait in the output.
    ///
    /// A hop waits while a block it needs is read, and the actor takes other calls in that
    /// time. A call that comes while hops are being made leaves them to the call that
    /// makes them: two at once would each take the same place in the sound.
    func fill() async {
        guard !isFilling else { return }
        isFilling = true
        defer { isFilling = false }
        while follower != nil, Double(output.waitingSampleCount) < Self.lead * Double(SoundTrack.sampleRate) {
            await makeHop()
        }
    }

    private func makeHop() async {
        if let lastScrub, ContinuousClock.now - lastScrub >= Self.restDelay {
            follower?.rest()
            self.lastScrub = nil
        }
        guard let step = follower?.step(count: stretcher.hop, continuation: stretcher.continuation) else { return }
        var place: Int?
        var direction = 1
        if case .frame(let position, let heading) = step {
            // The frame, the frames it is compared with and the one it goes on from.
            let reach = stretcher.frameLength + stretcher.tolerance + stretcher.hop
            await load((position - reach)...(position + reach))
            place = position
            direction = heading
        }
        // The player may have been stopped while a block was read.
        guard let follower else { return }
        readAhead(from: place ?? Int(follower.position), direction: direction)
        let blocks = blocks
        output.enqueue(stretcher.next(at: place, direction: direction) { start, count in
            Self.samples(from: start, count: count, in: blocks)
        })
    }

    /// Reads the blocks that hold a range of samples and are not read yet, and lets go of
    /// the blocks far from it.
    private func load(_ range: ClosedRange<Int>) async {
        let length = PlaybackTime.blockLength
        let needed = Self.block(of: range.lowerBound, length)...Self.block(of: range.upperBound, length)
        for index in needed where blocks[index] == nil {
            let block = await source.block(index)
            blocks[index] = .some(block)
        }
        for index in blocks.keys where index < needed.lowerBound - Self.keptBlocks || index > needed.upperBound + Self.keptBlocks {
            blocks[index] = nil
        }
    }

    /// Starts reading the block that the sound comes to within two seconds, so that the
    /// sound does not wait for it at the block's edge.
    private func readAhead(from position: Int, direction: Int) {
        let index = Self.block(of: position + direction * 2 * SoundTrack.sampleRate, PlaybackTime.blockLength)
        guard blocks[index] == nil, !blocksInReading.contains(index) else { return }
        blocksInReading.insert(index)
        Task {
            let block = await source.block(index)
            blocksInReading.remove(index)
            if follower != nil, blocks[index] == nil { blocks[index] = .some(block) }
        }
    }

    private static func block(of sample: Int, _ length: Int) -> Int {
        Int((Double(sample) / Double(length)).rounded(.down))
    }

    /// `count` samples from `start` on, from the blocks read; zeros where there is nothing.
    private static func samples(from start: Int, count: Int, in blocks: [Int: [Float]?]) -> [Float] {
        let length = PlaybackTime.blockLength
        var samples = [Float](repeating: 0, count: count)
        var index = start
        while index < start + count {
            let blockIndex = block(of: index, length)
            let offset = index - blockIndex * length
            let run = min(length - offset, start + count - index)
            if let block = blocks[blockIndex] ?? nil {
                samples.replaceSubrange((index - start)..<(index - start + run), with: block[offset..<(offset + run)])
            }
            index += run
        }
        return samples
    }
}
