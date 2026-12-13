import AVFAudio
import CoreAudio
import Foundation
import OSLog
import Synchronization

/// Records what the Mac plays through Core Audio process taps: a tap for each source, which
/// mixes to mono the processes that work for one app, or those that work for no app
/// (`SoundSource`), and records nothing else. Every tap is in one private aggregate device
/// that one input procedure reads: each callback brings one buffer for each tap, all at one
/// host time. A device of its own for each tap would cost a callback each; one device for
/// several taps costs about what one tap does. The device has nothing but taps, so no
/// microphone is opened with it, and the system keeps showing notifications while it runs.
///
/// A tap's processes are changed in place, without a gap: a process comes into Core Audio's
/// list when it first uses sound, and is given to its app's tap then. That happens a tenth of
/// a second or more before it first plays, so nothing of its sound is missed. A source new
/// to the device takes a tap kept with no process for it (`spareCount`); when none is left,
/// the device is made again with more, and the new device takes over from the old at the host
/// time of its first buffer, so that each source goes on without a gap or a sample twice.
///
/// The system asks the user once whether the app may record the Mac's sound. Until the user
/// allows it, the taps give silence.
final class SystemSoundTaps: SystemSoundInput {
    /// How many taps with no process a device keeps beyond those its sources use.
    static let spareCount = 4
    /// How long a tap that a source gave up stays empty before another source takes it. A
    /// change of a tap's processes takes effect a few milliseconds after it is made; until
    /// then the tap's samples are the last source's.
    static let quietTime: TimeInterval = 1
    private var generation = 0
    private var retiring: [Int: TapDevice] = [:]
    private let handover = TapHandover()
    private let delivery = DispatchQueue(label: "SystemSoundTaps", qos: .userInitiated)

    /// One tap of the device: the source it records for, and the processes it records.
    private struct Slot {
        var source: SoundSource?
        /// The processes, each with its process identifier: an object of Core Audio's list
        /// can come to stand for another process once its own has ended.
        var processes: [Process]
        /// When the source gave the tap up; `nil` while the source uses it.
        var freedAt: Date?
    }

    private struct Process: Equatable {
        let object: AudioObjectID
        let processID: pid_t?
    }

    private var device: TapDevice?
    private var slots: [Slot] = []
    private var sink: Sink?
    private var onChange: (@MainActor () -> Void)?
    private let logger = Logger(subsystem: "Sound", category: "SystemSoundTaps")

    func start(_ processes: [SoundSource: [AudioObjectID]], sink: @escaping Sink, onChange: @escaping @MainActor () -> Void) throws {
        self.sink = sink
        self.onChange = onChange
        let wanted = Self.processes(processes)
        let sources = wanted.keys.sorted { "\($0)" < "\($1)" }
        try remake(with: sources.map { Slot(source: $0, processes: wanted[$0] ?? []) })
    }

    func assign(_ processes: [SoundSource: [AudioObjectID]]) throws {
        guard let device else { throw AudioDeviceInput.Failure(step: "Changing the taps", status: kAudioHardwareBadObjectError) }
        let wanted = Self.processes(processes)
        let now = Date()
        var unplaced = Set(wanted.keys)
        for index in slots.indices {
            guard let source = slots[index].source else { continue }
            if let processes = wanted[source] {
                unplaced.remove(source)
                slots[index].freedAt = nil
                guard processes != slots[index].processes else { continue }
                try device.set(index, to: processes.map(\.object))
                slots[index].processes = processes
            } else if slots[index].freedAt == nil {
                try device.set(index, to: [])
                slots[index].processes = []
                slots[index].freedAt = now
            }
        }
        var needsMore: [SoundSource] = []
        for source in unplaced.sorted(by: { "\($0)" < "\($1)" }) {
            guard let index = slots.indices.first(where: { slots[$0].source == nil || (slots[$0].freedAt.map { now.timeIntervalSince($0) >= Self.quietTime } ?? false) }) else {
                needsMore.append(source)
                continue
            }
            let processes = wanted[source] ?? []
            // The tap gives the new source's samples from the change on; it was empty before.
            device.route(index, to: source)
            try device.set(index, to: processes.map(\.object))
            slots[index] = Slot(source: source, processes: processes)
        }
        guard !needsMore.isEmpty else { return }
        // Every tap is in use: the device is made again with taps for these too.
        let kept = slots.filter { $0.source != nil && $0.freedAt == nil }
        try remake(with: kept + needsMore.map { Slot(source: $0, processes: wanted[$0] ?? []) })
    }

    func stop() {
        device?.stop()
        device = nil
        for old in retiring.values { old.stop() }
        retiring = [:]
        slots = []
    }

    /// Keep the old device until a replacement has delivered a buffer. All consumers
    /// run on one serial queue, so a late buffer cannot pass a newer one.
    private func remake(with used: [Slot]) throws {
        guard let sink else { return }
        let slots = used + Array(repeating: Slot(source: nil, processes: []), count: Self.spareCount)
        let next = generation + 1
        let made = try TapDevice(
            taps: slots.map { $0.processes.map(\.object) }, sources: slots.map(\.source), queue: delivery,
            receive: { [weak self, handover] sources, buffers, rate, time in
                guard let buffer = buffers.first, buffer.mNumberChannels > 0 else { return }
                let frames = Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * MemoryLayout<Float>.size)
                guard let part = handover.take(next, at: time, frames: frames, rate: Int(rate.rounded())) else { return }
                if part.isFirst {
                    Task { @MainActor [weak self] in self?.retire(before: next) }
                }
                for index in buffers.indices where index < sources.count {
                    guard let source = sources[index] else { continue }
                    let buffer = buffers[index]
                    guard let data = buffer.mData else { continue }
                    let values = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
                    guard values.contains(where: { $0 != 0 }) else { continue }
                    let mono = AudioDeviceInput.mono(buffer)
                    guard part.skip < mono.count else { continue }
                    sink(source, Array(mono.dropFirst(part.skip)), rate, part.time)
                }
            },
            onChange: { [weak self] in
                guard let self, self.generation == next else { return }
                self.onChange?()
            }
        )
        if let device { retiring[generation] = device }
        generation = next
        device = made
        self.slots = slots
    }

    private func retire(before delivered: Int) {
        for generation in retiring.keys where generation < delivered {
            retiring.removeValue(forKey: generation)?.stop()
        }
    }

    /// Each source's processes with their process identifiers, in a stable order.
    private static func processes(_ processes: [SoundSource: [AudioObjectID]]) -> [SoundSource: [Process]] {
        processes.mapValues { objects in
            objects.sorted().map { Process(object: $0, processID: AudioObjectProperty.values(of: $0, kAudioProcessPropertyPID, as: pid_t.self).first) }
        }
    }
}

/// A private aggregate device of process taps, read by one input procedure.
private final class TapDevice {
    typealias Receive = @Sendable ([SoundSource?], UnsafeMutableAudioBufferListPointer, Double, UInt64) -> Void

    private nonisolated final class Routing: Sendable {
        let sources: Mutex<[SoundSource?]>
        init(_ sources: [SoundSource?]) { self.sources = Mutex(sources) }
    }

    private let taps: [AudioObjectID]
    private let uuids: [UUID]
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procedure: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private let routing: Routing
    private var input: AudioInputQueue?

    private static let watchedProperties: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
        (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput),
    ]

    /// - Parameters:
    ///   - taps: Each tap's processes.
    ///   - sources: The source of each tap's samples.
    ///   - queue: The serial delivery queue shared by all generations of the device.
    init(
        taps processes: [[AudioObjectID]], sources: [SoundSource?], queue: DispatchQueue,
        receive: @escaping Receive, onChange: @escaping @MainActor () -> Void
    ) throws {
        routing = Routing(sources)
        var taps: [AudioObjectID] = []
        var uuids: [UUID] = []
        do {
            for list in processes {
                let description = Self.description(list)
                var tap = AudioObjectID(kAudioObjectUnknown)
                try Self.check("Creating a tap", AudioHardwareCreateProcessTap(description, &tap))
                taps.append(tap)
                uuids.append(description.uuid)
            }
        } catch {
            for tap in taps { AudioHardwareDestroyProcessTap(tap) }
            throw error
        }
        self.taps = taps
        self.uuids = uuids
        do {
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "System Sound",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: uuids.map { [kAudioSubTapUIDKey: $0.uuidString, kAudioSubTapDriftCompensationKey: false] },
            ]
            try Self.check("Creating the aggregate device", AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate))
            let streams = AudioObjectProperty.values(of: aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput, as: AudioStreamID.self)
            let formats = streams.compactMap { AudioObjectProperty.values(of: $0, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self).first }
            guard streams.count == taps.count, formats.count == streams.count,
                  formats.allSatisfy({ $0.mFormatID == kAudioFormatLinearPCM && $0.mFormatFlags & kAudioFormatFlagIsFloat != 0 && $0.mBitsPerChannel == 32 }),
                  let sampleRate = formats.first?.mSampleRate, sampleRate > 0, formats.allSatisfy({ $0.mSampleRate == sampleRate })
            else { throw AudioDeviceInput.Failure(step: "Reading the taps' format", status: kAudioHardwareUnsupportedOperationError) }
            let channels = formats.reduce(0) { $0 + Int($1.mChannelsPerFrame) }
            guard channels > 0 else { throw AudioDeviceInput.Failure(step: "Reading tap channels", status: kAudioHardwareUnsupportedOperationError) }
            let input = AudioInputQueue(device: aggregate, channels: channels, sampleRate: sampleRate, queue: queue) { [routing] buffers, hostTime in
                receive(routing.sources.withLock { $0 }, buffers, sampleRate, hostTime)
            }
            self.input = input
            try Self.check("Creating the input procedure", AudioDeviceCreateIOProcIDWithBlock(&procedure, aggregate, nil, input.block))
            listen(onChange)
            try Self.check("Starting the device", AudioDeviceStart(aggregate, procedure))
        } catch {
            stop()
            throw error
        }
    }

    private static func description(_ processes: [AudioObjectID]) -> CATapDescription {
        let description = CATapDescription(monoMixdownOfProcesses: processes)
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "System Sound"
        return description
    }

    /// Changes the processes of one tap in place.
    func set(_ index: Int, to processes: [AudioObjectID]) throws {
        let changed = Self.description(processes)
        changed.uuid = uuids[index]
        var description: CATapDescription? = changed
        var address = AudioObjectProperty.address(kAudioTapPropertyDescription)
        let status = withUnsafeMutablePointer(to: &description) {
            AudioObjectSetPropertyData(taps[index], &address, 0, nil, UInt32(MemoryLayout<CATapDescription?>.size), $0)
        }
        try Self.check("Changing a tap", status)
    }

    /// Has the samples of one tap go to `source` from now on.
    func route(_ index: Int, to source: SoundSource) {
        routing.sources.withLock { $0[index] = source }
    }

    func stop() {
        if let listener {
            for (selector, scope) in Self.watchedProperties {
                var address = AudioObjectProperty.address(selector, scope: scope)
                AudioObjectRemovePropertyListenerBlock(aggregate, &address, .main, listener)
            }
        }
        listener = nil
        if let procedure {
            AudioDeviceStop(aggregate, procedure)
            AudioDeviceDestroyIOProcID(aggregate, procedure)
        }
        input?.finish()
        input = nil
        procedure = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        for tap in taps { AudioHardwareDestroyProcessTap(tap) }
    }

    private func listen(_ onChange: @escaping @MainActor () -> Void) {
        let reported = Mutex(false)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated {
                guard !reported.withLock({ defer { $0 = true }; return $0 }) else { return }
                onChange()
            }
        }
        for (selector, scope) in Self.watchedProperties {
            var address = AudioObjectProperty.address(selector, scope: scope)
            AudioObjectAddPropertyListenerBlock(aggregate, &address, .main, listener)
        }
        self.listener = listener
    }

    private static func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else { throw AudioDeviceInput.Failure(step: step, status: status) }
    }
}

/// The last sample delivered by any generation of a tap device. A new generation first
/// contributes the part beyond the last one. Convert only differences in host time to
/// positions, rounding to the nearest sample even at rates such as 44.1 kHz.
nonisolated final class TapHandover: Sendable {
    struct Part: Equatable {
        let skip: Int
        let time: UInt64
        let isFirst: Bool
    }

    private struct State {
        var generation = 0
        var end: UInt64 = 0
    }

    private let state = Mutex(State())
    private let ticks = AVAudioTime.hostTime(forSeconds: 1)

    func take(_ generation: Int, at time: UInt64, frames: Int, rate: Int) -> Part? {
        guard frames > 0, rate > 0 else { return nil }
        return state.withLock { state in
            guard generation >= state.generation else { return nil }
            let past = state.end > time ? state.end - time : 0
            let offset = (UInt128(past) * UInt128(rate) + UInt128(ticks / 2)) / UInt128(ticks)
            guard offset < frames else { return nil }
            let skip = Int(offset)
            let first = generation > state.generation
            state.generation = generation
            func at(_ sample: Int) -> UInt64 {
                time + (UInt64(sample) * ticks + UInt64(rate / 2)) / UInt64(rate)
            }
            state.end = at(frames)
            return Part(skip: skip, time: at(skip), isFirst: first)
        }
    }
}
