import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import App

/// Hearing a device through an input procedure of its own: a microphone, and the aggregate
/// device that holds the tap of what the Mac plays.
@Suite struct AudioDeviceInputTests {
    @Test func onlyConnectedDevicesNeedTheirListenersRemoved() {
        var inputs = AudioStateSource.InputListeners()
        let stopped = Mutex<[AudioObjectID]>([])
        var added: [AudioObjectID] = []
        func listen(_ id: AudioObjectID) -> AudioStateSource.InputListeners.Stop {
            added.append(id)
            return { stopped.withLock { $0.append(id) } }
        }
        #expect(inputs.update(devices: [1, 2, 3], inputs: [1, 2, 3], listen: listen).isEmpty)
        // One device disappeared, another lost its input, the third is unchanged.
        let stops = inputs.update(devices: [2, 3, 4], inputs: [3, 4], listen: listen)
        for stop in stops { stop() }
        #expect(added.sorted() == [1, 2, 3, 4])
        #expect(stopped.withLock { $0 } == [2])
        for stop in inputs.update(devices: [2, 4], inputs: [], listen: listen) { stop() }
        #expect(stopped.withLock { $0 } == [2, 4])
    }

    /// Every channel of every buffer counts the same, whether a device gives one buffer of
    /// interleaved channels or one buffer for each channel.
    @Test func everyChannelOfEveryBufferIsMixedIntoOne() {
        func mix(_ buffers: [(channels: UInt32, samples: [Float])]) -> [Float] {
            let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
            defer {
                for buffer in list { buffer.mData?.deallocate() }
                free(list.unsafeMutablePointer)
            }
            for (index, buffer) in buffers.enumerated() {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: buffer.samples.count)
                data.initialize(from: buffer.samples, count: buffer.samples.count)
                list[index] = AudioBuffer(mNumberChannels: buffer.channels, mDataByteSize: UInt32(buffer.samples.count * MemoryLayout<Float>.size), mData: data)
            }
            return AudioDeviceInput.mono(list)
        }
        #expect(mix([(1, [0.5, -0.5, 0.25])]) == [0.5, -0.5, 0.25])
        #expect(mix([(2, [1, 0, 0.5, 0.5, -1, 1])]) == [0.5, 0.5, 0])
        #expect(mix([(1, [1, 0.5]), (1, [0, 0.5])]) == [0.5, 0.5])
        #expect(mix([(2, [1, 1, 0, 0]), (1, [1, 0])]) == [1, 0])
    }

    @Test func theRingKeepsBothBuffersWithTheirOwnSamplesAndTime() {
        let taken = Mutex<[[Float]]>([])
        let queue = DispatchQueue(label: "test-input")
        let ring = AudioInputQueue(channels: 2, frames: 4, sampleRate: 48_000, queue: queue) { buffers, time in
            let samples = AudioDeviceInput.mono(buffers)
            taken.withLock { $0.append([Float(time)] + samples) }
        }
        let callback = ring.block
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var first: [Float] = [1, 0, -1, 1]
        var second: [Float] = [0, 1, 1, -1]
        first.withUnsafeMutableBytes { left in
            second.withUnsafeMutableBytes { right in
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(left.count), mData: left.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(right.count), mData: right.baseAddress)
                var time = AudioTimeStamp()
                var now = AudioTimeStamp()
                var outputTime = AudioTimeStamp()
                var output = AudioBufferList()
                queue.suspend()
                time.mHostTime = 10
                callback(&now, list.unsafeMutablePointer, &time, &output, &outputTime)
                left.storeBytes(of: Float(-1), as: Float.self)
                time.mHostTime = 20
                callback(&now, list.unsafeMutablePointer, &time, &output, &outputTime)
                queue.resume()
            }
        }
        ring.finish()
        #expect(taken.withLock { $0 } == [[10, 0.5, 0.5, 0, 0], [20, -0.5, 0.5, 0, 0]])
    }

    @Test func aLargerBufferKeepsEveryFrameAtItsTime() {
        let queue = DispatchQueue(label: "test-large-input")
        let result = Mutex<[[Float]]>([])
        let ring = AudioInputQueue(channels: 2, frames: 2, sampleRate: 48_000, queue: queue) { buffers, time in
            result.withLock { $0.append([Float(time)] + AudioDeviceInput.mono(buffers)) }
        }
        let callback = ring.block
        var sound: [Float] = [1, 1, 2, 2, 3, 3, 4, 4, 5, 5]
        sound.withUnsafeMutableBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            var time = AudioTimeStamp(), now = AudioTimeStamp(), outputTime = AudioTimeStamp()
            var output = AudioBufferList()
            time.mHostTime = 10
            callback(&now, &list, &time, &output, &outputTime)
        }
        ring.finish()
        let ticks = Double(AudioConvertNanosToHostTime(1_000_000_000)) / 48_000
        #expect(result.withLock { $0 } == [[10, 1, 2], [Float(10 + (ticks * 2).rounded()), 3, 4], [Float(10 + (ticks * 4).rounded()), 5]])
    }

    /// Records the Mac's input device for `TEST_RUNNER_LIVE_MICROPHONE_SECONDS` seconds. The
    /// input must deliver sound the whole time without stopping by itself: opening a device
    /// may not change its configuration and so interrupt the recording it began. Needs a
    /// microphone and the permission to record it.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["LIVE_MICROPHONE_SECONDS"] != nil))
    @MainActor func theInputDeviceIsHeardWithoutInterruption() async throws {
        let seconds = try #require(Double(ProcessInfo.processInfo.environment["LIVE_MICROPHONE_SECONDS"] ?? ""))
        var address = AudioObjectProperty.address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        let device = try #require(MicrophoneDevice(id: id))
        let frames = Mutex(0)
        let rates = Mutex<Set<Double>>([])
        var interruptions = 0
        let input = MicrophoneInput(device: device)
        try input.start(sink: { samples, sampleRate, _ in
            frames.withLock { $0 += samples.count }
            rates.withLock { _ = $0.insert(sampleRate) }
        }, onInterruption: { interruptions += 1 })
        try await Task.sleep(for: .seconds(seconds))
        input.stop()
        let heard = frames.withLock { $0 }
        let rate = try #require(rates.withLock { $0 }.first)
        print("LIVE-MICROPHONE device \(device.name) frames \(heard) rate \(rate) interruptions \(interruptions)")
        #expect(interruptions == 0)
        #expect(Double(heard) > rate * seconds * 0.8)
    }

    /// Check the aggregate device's clock on an empty tap. Count frames before delivery to
    /// the recorder, where the silent buffers of such a tap would all have been skipped.
    /// This exercises TapDevice directly. The handover between devices is tested with
    /// synthetic host times, without reading any process's audio.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["LIVE_MICROPHONE_SECONDS"] != nil))
    @MainActor func theTapDeviceDeliversFramesWithoutInterruption() async throws {
        let seconds = try #require(Double(ProcessInfo.processInfo.environment["LIVE_MICROPHONE_SECONDS"] ?? ""))
        let frames = Mutex(0)
        let rates = Mutex<Set<Double>>([])
        var changes = 0
        let tap = try TapDevice(
            taps: [[]], sources: [.system], queue: DispatchQueue(label: "TestTap"),
            receive: { _, buffers, sampleRate, _ in
                guard let buffer = buffers.first, buffer.mNumberChannels > 0 else { return }
                let count = Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * MemoryLayout<Float>.size)
                frames.withLock { $0 += count }
                rates.withLock { _ = $0.insert(sampleRate) }
            },
            onChange: { changes += 1 }
        )
        try await Task.sleep(for: .seconds(seconds))
        tap.stop()
        let heard = frames.withLock { $0 }
        let rate = try #require(rates.withLock { $0 }.first)
        print("LIVE-TAP frames \(heard) rate \(rate) changes \(changes)")
        #expect(changes == 0)
        #expect(Double(heard) > rate * seconds * 0.8)
    }
}
