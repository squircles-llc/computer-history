import AVFoundation
import CoreAudio
import Foundation
import OSLog
import Synchronization

/// A single-producer, single-consumer ring buffer. The device callback only copies into
/// preallocated slots and publishes a write position. Mixing, routing, allocating arrays
/// and sending samples to the recorder all happen on the consumer's queue.
nonisolated final class AudioInputQueue: Sendable {
    /// Each slot belongs to the producer until it publishes the slot with a release store
    /// and to the consumer until it releases the slot in turn. Neither retains a pointer
    /// past that transfer.
    private final class Slot: @unchecked Sendable {
        let buffers: UnsafeMutableAudioBufferListPointer
        let capacity: Int
        private let storage: UnsafeMutableRawPointer
        var hostTime: UInt64 = 0

        init(channels: Int, frames: Int) {
            capacity = channels * frames * MemoryLayout<Float>.stride
            storage = .allocate(byteCount: capacity, alignment: MemoryLayout<Float>.alignment)
            storage.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
            buffers = AudioBufferList.allocate(maximumBuffers: channels)
        }

        deinit {
            storage.deallocate()
            free(buffers.unsafeMutablePointer)
        }

        func copy(_ input: UnsafeMutableAudioBufferListPointer, channels: Int, frames: Range<Int>, at time: UInt64) -> Bool {
            guard input.count > 0, input.count <= channels else { return false }
            buffers.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(input.count)
            var offset = 0
            for index in input.indices {
                let buffer = input[index]
                let stride = Int(buffer.mNumberChannels) * MemoryLayout<Float>.stride
                let bytes = frames.count * stride
                guard stride > 0, frames.upperBound * stride <= Int(buffer.mDataByteSize), offset + bytes <= capacity else { return false }
                let output = storage.advanced(by: offset)
                if let data = buffer.mData {
                    output.copyMemory(from: data.advanced(by: frames.lowerBound * stride), byteCount: bytes)
                } else {
                    output.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
                }
                buffers[index] = AudioBuffer(mNumberChannels: buffer.mNumberChannels, mDataByteSize: UInt32(bytes), mData: output)
                offset += bytes
            }
            hostTime = time
            return offset > 0
        }
    }

    typealias Consumer = @Sendable (UnsafeMutableAudioBufferListPointer, UInt64) -> Void

    private let slots: [Slot]
    private let channels: Int
    private let frames: Int
    private let ticksPerFrame: Double
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let lost = Atomic<Int>(0)
    private let signal: any DispatchSourceUserDataAdd
    private let queue: DispatchQueue
    private let consume: Consumer

    convenience init(device: AudioObjectID, channels: Int, sampleRate: Double, queue: DispatchQueue, consume: @escaping Consumer) {
        let frames = AudioObjectProperty.values(of: device, kAudioDevicePropertyBufferFrameSize, as: UInt32.self).first ?? 0
        self.init(channels: channels, frames: max(Int(frames), 1024), sampleRate: sampleRate, queue: queue, consume: consume)
    }

    init(channels: Int, frames: Int, sampleRate: Double, queue: DispatchQueue, consume: @escaping Consumer) {
        self.channels = channels
        self.frames = frames
        self.ticksPerFrame = 1 / (AVAudioTime.seconds(forHostTime: 1) * sampleRate)
        self.slots = (0..<32).map { _ in Slot(channels: channels, frames: frames) }
        self.queue = queue
        self.consume = consume
        signal = DispatchSource.makeUserDataAddSource(queue: queue)
        signal.setEventHandler { [weak self] in self?.drain() }
        signal.activate()
    }

    var block: AudioDeviceIOBlock {
        { [self] _, input, time, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if !enqueue(buffers, at: time.pointee.mHostTime) { lost.wrappingAdd(1, ordering: .relaxed) }
            signal.add(data: 1)
        }
    }

    /// A device can change the size of its buffers without changing the format.
    /// Split a larger buffer across successive slots, without allocating in the
    /// callback. Publish all its parts together or leave the write position alone.
    private func enqueue(_ buffers: UnsafeMutableAudioBufferListPointer, at time: UInt64) -> Bool {
        guard let first = buffers.first, first.mNumberChannels > 0 else { return false }
        let count = Int(first.mDataByteSize) / (Int(first.mNumberChannels) * MemoryLayout<Float>.stride)
        guard count > 0 else { return false }
        var write = head.load(ordering: .relaxed)
        let read = tail.load(ordering: .acquiring)
        var start = 0
        while start < count {
            let next = (write + 1) % slots.count
            let end = min(count, start + frames)
            let stamp = time + UInt64((Double(start) * ticksPerFrame).rounded())
            guard next != read, slots[write].copy(buffers, channels: channels, frames: start..<end, at: stamp) else { return false }
            write = next
            start = end
        }
        head.store(write, ordering: .releasing)
        return true
    }

    /// Called after the device's procedure has stopped, before the sink is retired.
    func finish() {
        signal.cancel()
        queue.sync { drain() }
    }

    private func drain() {
        let missed = lost.exchange(0, ordering: .relaxed)
        if missed > 0 { Logger(subsystem: "Sound", category: "AudioInputQueue").error("Missed \(missed) input buffers") }
        var read = tail.load(ordering: .relaxed)
        while read != head.load(ordering: .acquiring) {
            let slot = slots[read]
            consume(slot.buffers, slot.hostTime)
            read = (read + 1) % slots.count
            tail.store(read, ordering: .releasing)
        }
    }
}
