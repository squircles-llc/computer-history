import Foundation
import OSLog
import Synchronization

/// Plays the recorded sound from a moment on, at its own speed, as the timeline asks:
/// from the moment under the playhead while the timeline rests, and nothing while the
/// user moves it.
///
/// The player makes the sound a little ahead of where it is heard (`lead`) and gives it to
/// its output in pieces of one hop. It reads the sound a block at a time, one block at
/// once: the block the sound is in, then the block it comes to next. A block that is no
/// longer wanted when another is, is given up, and its reading ends before the next begins.
actor SoundPlayer {
    /// How much sound waits in the output: enough to outlast a late turn of the loop, and
    /// no more, since a pause is heard only after it.
    static let lead: TimeInterval = 0.1
    /// The sound given to the output at a time: 10 ms.
    static let hop = SoundTrack.sampleRate / 100
    /// How many turns of the loop (10 ms each) in a row nothing must wait in the output before
    /// it is stopped: the fade (`PlaybackTime.fadeLength`) is in the device's buffers for a
    /// while after the output has taken it, and stopping the device cuts what is there.
    static let turnsBeforeStop = 5
    /// The most turns of the loop the output is kept for after a stop: one whose device has
    /// gone (made again after a change of device, and failed) never says that it is empty.
    static let stopTurnLimit = 50
    /// How long before the sound comes to a block the block is read.
    private static let readAhead = 2 * SoundTrack.sampleRate

    /// What the timeline asks of the player.
    enum Command: Sendable {
        /// Play from a moment on, until the moment at which playing stops: the end of the
        /// recording the playhead is in. What played before is no longer heard. `turn`
        /// names this command in what the player says is heard (`playing`).
        case play(from: Date, until: Date, turn: Int)
        /// Nothing is heard until the next `play`; the output stays open.
        case pause
        /// Nothing is heard, and nothing is kept open: the output is stopped once the sound
        /// that was let go of has faded out.
        case stop
        /// What the source gives has changed (the apps excluded): what was read is read again.
        case sourceDidChange
    }

    /// The moment being heard, and the `play` command it follows from.
    struct Playing: Sendable, Equatable {
        let date: Date
        let turn: Int
        /// Whether the sound has come to the moment at which playing stops.
        var hasEnded = false
    }

    /// The sound of a `play` command, as the output counts it: the output has heard
    /// nothing of it at `start`, and each sample it hears is the next of the line.
    private struct Course {
        let start: Int
        let limit: Int
        let turn: Int
    }

    /// Where the sound is.
    private struct Place {
        /// The sample given to the output next.
        var position: Int
        /// The sample at which playing stops.
        let limit: Int
        let turn: Int
        /// Whether nothing of this place was given to the output yet: its sound fades in.
        var isBeginning = true
    }

    /// A block being read.
    private struct Reading {
        let index: Int
        let task: Task<Void, Never>
    }

    private let source: any PlaybackSource
    private let output: any SoundOutput
    /// What the player's turns wait on.
    private let clock: any Clock<Duration>
    private let onPlayed: @Sendable ([PlayedSound]) -> Void
    private var place: Place?
    /// The sound the output is given; `nil` while it is given none. Kept apart from the
    /// actor's own state so that the moment heard can be read at any time, from anywhere.
    private let course = Mutex<Course?>(nil)
    private var isOutputStarted = false
    /// While the output is to stop once the fade of the sound let go of has been heard: the
    /// turns of the loop since the stop, and how many of the last found nothing waiting.
    private var stopping: (turns: Int, emptyTurns: Int)?
    /// The blocks read; `nil` inside for a block with nothing to hear.
    private var blocks: [Int: [Float]?] = [:]
    /// The block wanted that is being read, if any.
    private var reading: Reading?
    /// The reading begun last, wanted or given up: the next begins when it has ended.
    private var lastReading: Task<Void, Never>?
    private var loop: Task<Void, Never>?
    /// The commands, performed one at a time in the order they were sent (`OrderedTasks`).
    private let commands = OrderedTasks(priority: .userInitiated)
    private let logger = Logger(subsystem: "Playback", category: "SoundPlayer")

    /// - Parameter clock: The clock the player waits on between its turns, which make
    ///   sound for the output as it hears what waits.
    /// - Parameter onPlayed: Given what the output played, at each turn of the loop: the
    ///   recording of what this app plays (`SoundTrack.played`).
    init(source: any PlaybackSource, output: any SoundOutput, clock: any Clock<Duration>, onPlayed: @escaping @Sendable ([PlayedSound]) -> Void = { _ in }) {
        self.source = source
        self.output = output
        self.clock = clock
        self.onPlayed = onPlayed
    }

    deinit {
        loop?.cancel()
        reading?.task.cancel()
    }

    /// Has a command performed after those sent before.
    nonisolated func send(_ command: Command) {
        commands.add { [weak self] in await self?.perform(command) }
    }

    /// Returns once every command sent before has been performed.
    nonisolated func performed() async {
        await commands.add {}.value
    }

    func perform(_ command: Command) {
        switch command {
        case .play(let date, let limit, let turn):
            play(from: Int(PlaybackTime.sample(at: date).rounded()), until: Int(PlaybackTime.sample(at: limit).rounded()), turn: turn)
        case .pause:
            guard place != nil else { return }
            place = nil
            course.withLock { $0 = nil }
            output.flush()
            giveUpReading()
        case .stop:
            place = nil
            course.withLock { $0 = nil }
            giveUpReading()
            blocks = [:]
            guard isOutputStarted, stopping == nil else { return }
            output.flush()
            stopping = (0, 0)
            startLoop()
        case .sourceDidChange:
            giveUpReading()
            blocks = [:]
            fill()
        }
    }

    private func play(from position: Int, until limit: Int, turn: Int) {
        // The output starts its count over: until it has, no moment is heard.
        course.withLock { $0 = nil }
        if !isOutputStarted {
            do {
                try output.start()
            } catch {
                logger.error("Could not start the sound output: \(error.localizedDescription)")
                return
            }
            isOutputStarted = true
        } else {
            output.flush()
        }
        stopping = nil
        place = Place(position: position, limit: limit, turn: turn)
        course.withLock { $0 = Course(start: position, limit: limit, turn: turn) }
        startLoop()
        fill()
    }

    /// Starts the loop that makes sound as the output hears it, unless it runs.
    private func startLoop() {
        guard loop == nil else { return }
        loop = Task(priority: .userInitiated) { [weak self, clock] in
            while !Task.isCancelled {
                await self?.turn()
                try? await clock.sleep(for: .milliseconds(10))
            }
        }
    }

    private func stopOutput() {
        passOnPlayed()
        loop?.cancel()
        loop = nil
        stopping = nil
        output.stop()
        isOutputStarted = false
    }

    /// The moment heard at a time on the host's clock (seconds, as `CACurrentMediaTime`
    /// counts them), by the output's own count of what it has heard; `nil` while nothing
    /// plays: before the first `play` and after a `pause` or a `stop`. Once the sound has
    /// reached its limit, the moment is the limit, to the sample, and the sound has ended.
    /// While the sound waits for a block to be read, the moment stands still with it.
    ///
    /// The answer is read under one lock with the output's count, without a wait for the
    /// player's other work, so the timeline can ask at every refresh of the display.
    nonisolated func playing(at hostTime: TimeInterval) -> Playing? {
        course.withLock { course in
            guard let course else { return nil }
            let heard = output.heardSampleCount(at: hostTime)
            let date = Self.moment(heardSampleCount: heard, from: course.start, until: course.limit)
            return Playing(date: date, turn: course.turn, hasEnded: Double(course.start) + heard >= Double(course.limit))
        }
    }

    /// The moment heard when the output has heard `heardSampleCount` samples of a sound
    /// that began at sample `start` of the line and ends at `limit`.
    static func moment(heardSampleCount: Double, from start: Int, until limit: Int) -> Date {
        PlaybackTime.date(ofSample: min(Double(start) + max(heardSampleCount, 0), Double(max(limit, start))))
    }

    /// One turn of the loop: makes sound for the output, or, while the player stops, stops
    /// the output once the fade has been heard.
    func turn() {
        passOnPlayed()
        guard var stopping else { return fill() }
        stopping.turns += 1
        stopping.emptyTurns = output.waitingSampleCount == 0 ? stopping.emptyTurns + 1 : 0
        if stopping.emptyTurns >= Self.turnsBeforeStop || stopping.turns >= Self.stopTurnLimit {
            stopOutput()
        } else {
            self.stopping = stopping
        }
    }

    /// Gives on what the output played since the last turn.
    private func passOnPlayed() {
        let played = output.takePlayed()
        if !played.isEmpty { onPlayed(played) }
    }

    /// Makes sound until `lead` seconds of it wait in the output, as far as the blocks read
    /// allow, and has the block read that the sound needs next. Where the sound's block is
    /// not read yet, nothing is made until it is: the sound waits for it.
    func fill() {
        guard var place else { return }
        defer { self.place = place }
        let length = PlaybackTime.blockLength
        while place.position < place.limit, Double(output.waitingSampleCount) < Self.lead * Double(SoundTrack.sampleRate) {
            let count = min(Self.hop, place.limit - place.position)
            let needed = Self.block(of: place.position, length)...Self.block(of: place.position + count - 1, length)
            if let missing = needed.first(where: { blocks[$0] == nil }) {
                read(missing)
                return
            }
            var samples = Self.samples(from: place.position, count: count, in: blocks)
            if place.isBeginning {
                let fade = min(PlaybackTime.fadeLength, samples.count)
                for index in 0..<fade { samples[index] *= Float(index) / Float(fade) }
                place.isBeginning = false
            }
            output.enqueue(samples)
            place.position += count
        }
        let current = Self.block(of: place.position, length)
        for index in blocks.keys where abs(index - current) > 1 { blocks[index] = nil }
        // The block the sound comes to next is read before the sound is there.
        let next = Self.block(of: place.position + Self.readAhead, length)
        if reading == nil, next != current, next * length < place.limit, blocks[next] == nil { read(next) }
    }

    /// Has a block read, in place of the block being read when that is another: its
    /// reading is given up and ends before this one begins.
    private func read(_ index: Int) {
        guard reading?.index != index else { return }
        reading?.task.cancel()
        let previous = lastReading
        let task = Task(priority: .userInitiated) { [source, weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let block = await source.block(index)
            guard !Task.isCancelled else { return }
            await self?.didRead(index, block)
        }
        reading = Reading(index: index, task: task)
        lastReading = task
    }

    private func didRead(_ index: Int, _ block: [Float]?) {
        // A reading given up meanwhile is not the one in `reading`, and its block is not kept.
        guard reading?.index == index, !Task.isCancelled else { return }
        reading = nil
        blocks[index] = .some(block)
        fill()
    }

    private func giveUpReading() {
        reading?.task.cancel()
        reading = nil
    }

    private static func block(of sample: Int, _ length: Int) -> Int {
        Int((Double(sample) / Double(length)).rounded(.down))
    }

    /// `count` samples from `start` on, from the blocks read; zeros where there is nothing.
    /// Over the first `PlaybackTime.fadeLength` samples of a block, the block before, when it
    /// is read and goes on past its end, crosses over to it: a block's sound is made on its
    /// own, and two made apart need not meet without a step.
    private static func samples(from start: Int, count: Int, in blocks: [Int: [Float]?]) -> [Float] {
        let length = PlaybackTime.blockLength
        let fade = PlaybackTime.fadeLength
        var samples = [Float](repeating: 0, count: count)
        var index = start
        while index < start + count {
            let blockIndex = block(of: index, length)
            let offset = index - blockIndex * length
            let run = min(length - offset, start + count - index)
            if let block = blocks[blockIndex] ?? nil {
                samples.replaceSubrange((index - start)..<(index - start + run), with: block[offset..<(offset + run)])
            }
            if offset < fade, let before = blocks[blockIndex - 1] ?? nil, before.count >= length + fade {
                for position in offset..<min(fade, offset + run) {
                    let weight = Float(position) / Float(fade)
                    let sample = index - start + position - offset
                    samples[sample] = before[length + position] * (1 - weight) + samples[sample] * weight
                }
            }
            index += run
        }
        return samples
    }
}
