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

        func copy(_ input: UnsafeMutableAudioBufferListPointer, channels: Int, at time: UInt64) -> Bool {
            guard input.count > 0, input.count <= channels else { return false }
            buffers.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(input.count)
            var offset = 0
            for index in input.indices {
                let buffer = input[index]
                let bytes = Int(buffer.mDataByteSize)
                guard offset + bytes <= capacity else { return false }
                let output = storage.advanced(by: offset)
                if let data = buffer.mData {
                    output.copyMemory(from: data, byteCount: bytes)
                } else {
                    output.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
                }
                buffers[index] = AudioBuffer(mNumberChannels: buffer.mNumberChannels, mDataByteSize: buffer.mDataByteSize, mData: output)
                offset += bytes
            }
            hostTime = time
            return offset > 0
        }
    }

    typealias Consumer = @Sendable (UnsafeMutableAudioBufferListPointer, UInt64) -> Void

    private let slots: [Slot]
    private let channels: Int
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let lost = Atomic<Int>(0)
    private let signal: any DispatchSourceUserDataAdd
    private let queue: DispatchQueue
    private let consume: Consumer

    convenience init(device: AudioObjectID, channels: Int, queue: DispatchQueue, consume: @escaping Consumer) {
        let frames = AudioObjectProperty.values(of: device, kAudioDevicePropertyBufferFrameSize, as: UInt32.self).first ?? 0
        self.init(channels: channels, frames: max(Int(frames), 1024), queue: queue, consume: consume)
    }

    init(channels: Int, frames: Int, queue: DispatchQueue, consume: @escaping Consumer) {
        self.channels = channels
        self.slots = (0..<32).map { _ in Slot(channels: channels, frames: frames) }
        self.queue = queue
        self.consume = consume
        signal = DispatchSource.makeUserDataAddSource(queue: queue)
        signal.setEventHandler { [weak self] in self?.drain() }
        signal.activate()
    }

    var block: AudioDeviceIOBlock {
        { [self] _, input, time, _, _ in
            let write = head.load(ordering: .relaxed)
            let next = (write + 1) % slots.count
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if next != tail.load(ordering: .acquiring), slots[write].copy(buffers, channels: channels, at: time.pointee.mHostTime) {
                head.store(next, ordering: .releasing)
            } else {
                lost.wrappingAdd(1, ordering: .relaxed)
            }
            signal.add(data: 1)
        }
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
