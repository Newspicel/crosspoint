import CoreAudio
import Foundation
import RTAudio
import RouteCore

// The classes in this file belong to the engine's queue: they are created,
// used and released there and nowhere else. `@unchecked Sendable` says that
// this is kept by the engine, not checked by the compiler.

/// One IOProc on a device. Owns the real-time context the proc runs with.
final class IOUnit: @unchecked Sendable {
    let deviceID: AudioObjectID
    let io: OpaquePointer
    private var procID: AudioDeviceIOProcID?
    private var started = false

    // The initialisers in this file create every resource in locals first
    // and assign the stored properties last. A failable initialiser that
    // fails after the object is complete runs `deinit`, which would release
    // the same resource a second time.
    init?(deviceID: AudioObjectID) {
        guard let io = cp_io_create() else { return nil }
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(deviceID, cp_io_proc, UnsafeMutableRawPointer(io), &procID)
        guard status == noErr, let procID else {
            log.error("IOProc creation failed on device \(deviceID): \(status)")
            cp_io_destroy(io)
            return nil
        }
        self.deviceID = deviceID
        self.io = io
        self.procID = procID
    }

    func start() -> Bool {
        guard !started, let procID else { return started }
        let status = AudioDeviceStart(deviceID, procID)
        if status != noErr { log.error("AudioDeviceStart failed on device \(self.deviceID): \(status)") }
        started = status == noErr
        return started
    }

    /// Stops the proc and waits until the audio thread has left it.
    func stop() {
        guard let procID else { return }
        if started { AudioDeviceStop(deviceID, procID) }
        AudioDeviceDestroyIOProcID(deviceID, procID)
        self.procID = nil
        started = false
        cp_io_wait_cycle(io)
    }

    var sampleRate: Double {
        deviceID.read(kAudioDevicePropertyNominalSampleRate, default: Float64(0))
    }

    var bufferFrames: UInt32 {
        deviceID.read(kAudioDevicePropertyBufferFrameSize, default: UInt32(512))
    }

    deinit {
        stop()
        cp_io_destroy(io)
    }
}

/// An output device we mix into.
final class SinkUnit: @unchecked Sendable {
    /// What tells sinks apart: the device, or for a slot of the virtual mic
    /// the app that listens on it.
    let key: String
    let uid: String
    let unit: IOUnit
    let sink: OpaquePointer
    let sampleRate: Double
    let bufferFrames: UInt32

    /// `slot` picks a channel pair of the virtual mic's feed device; `nil`
    /// plays on the device's normal stereo pair.
    init?(key: String, uid: String, slot: Int?) {
        guard let deviceID = AudioObjectID.device(forUID: uid),
              let unit = IOUnit(deviceID: deviceID)
        else { return nil }
        let channels = deviceID.channelCount(scope: kAudioObjectPropertyScopeOutput)
        let rate = unit.sampleRate
        guard channels > 0, rate > 0 else { return nil }

        let left: UInt32
        let right: UInt32
        if let slot {
            guard slot >= 0, slot * 2 + 1 < channels else { return nil }
            left = UInt32(slot * 2)
            right = left + 1
        } else {
            // Multichannel interfaces say which pair is "the" stereo output.
            var pair = deviceID.readArray(kAudioDevicePropertyPreferredChannelsForStereo,
                                          scope: kAudioObjectPropertyScopeOutput, of: UInt32.self)
            if pair.count != 2 || pair.contains(where: { $0 == 0 || Int($0) > channels }) { pair = [1, 2] }
            left = pair[0] - 1
            right = channels > 1 ? pair[1] - 1 : left   // same index means mono
        }
        guard let sink = cp_sink_create() else { return nil }
        cp_io_set_output_channels(unit.io, left, right)
        cp_io_set_sink(unit.io, sink)

        self.key = key
        self.uid = uid
        self.unit = unit
        self.sink = sink
        sampleRate = rate
        bufferFrames = unit.bufferFrames
    }

    func start() -> Bool { unit.start() }

    /// IO cycles the device has run so far: zero until it really plays.
    var cycles: UInt64 { cp_io_cycles(unit.io) }

    /// `false` when the device was replaced or changed its sample rate or
    /// buffer size. Routes are cushioned for the buffer they were made
    /// with; a larger one would run them dry on every cycle.
    var isCurrent: Bool {
        AudioObjectID.device(forUID: uid) == unit.deviceID && unit.sampleRate == sampleRate
            && unit.bufferFrames == bufferFrames
    }

    deinit {
        unit.stop()
        cp_sink_destroy(sink)
    }
}

/// A process tap plus the private aggregate device that delivers its audio.
final class ProcessTap: @unchecked Sendable {
    let tapID: AudioObjectID
    let aggregateID: AudioObjectID
    private(set) var processes: [AudioObjectID]
    private(set) var mute: CATapMuteBehavior
    /// Device clocking the aggregate, if one was needed.
    let clockUID: String?
    private let description: CATapDescription

    /// `clockUID` adds a real device to the aggregate as its clock. Without
    /// it the aggregate holds nothing but the tap, which keeps it independent
    /// of any output staying connected.
    init?(name: String, processes: [AudioObjectID], mute: CATapMuteBehavior, clockUID: String?) {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Crosspoint: \(name)"
        description.isPrivate = true
        description.muteBehavior = mute

        var tapID = AudioObjectID.unknown
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != .unknown else {
            log.error("Process tap for \(name, privacy: .public) failed: \(status)")
            return nil
        }

        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Crosspoint Tap (\(name))",
            kAudioAggregateDeviceUIDKey: CrosspointDriver.tapAggregatePrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[String: Any]](),
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        if let clockUID {
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = clockUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: clockUID]]
        }
        var aggregateID = AudioObjectID.unknown
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != .unknown else {
            log.error("Tap aggregate for \(name, privacy: .public) failed: \(status)")
            AudioHardwareDestroyProcessTap(tapID)
            return nil
        }
        self.tapID = tapID
        self.aggregateID = aggregateID
        self.processes = processes
        self.mute = mute
        self.clockUID = clockUID
        self.description = description
    }

    /// The device that clocked this tap was unplugged; it has to be rebuilt.
    var lostClock: Bool {
        clockUID.map { AudioObjectID.device(forUID: $0) == nil } ?? false
    }

    /// Changes which processes are captured or whether they are silenced,
    /// without tearing the tap down.
    func update(processes: [AudioObjectID], mute: CATapMuteBehavior) -> Bool {
        guard processes != self.processes || mute != self.mute else { return true }
        description.processes = processes
        description.muteBehavior = mute
        do {
            try AudioHardwareTap(id: tapID).setDescription(description)
            self.processes = processes
            self.mute = mute
            return true
        } catch {
            log.error("Updating tap failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    deinit {
        AudioHardwareDestroyAggregateDevice(aggregateID)
        AudioHardwareDestroyProcessTap(tapID)
    }
}

/// The driver's Return, recorded whole: one source for each app slot. All
/// slots are recorded while it runs, so an app that starts to play is
/// recorded from its first frame, before Crosspoint even knows which app
/// it is. Each source keeps its last second or so, which a route made late
/// starts with: an output that takes a moment to start up, as Bluetooth
/// headphones do, still plays all of a sound, as it would without Crosspoint.
final class ReturnCapture: @unchecked Sendable {
    let unit: IOUnit
    let sources: [OpaquePointer]
    let sampleRate: Double
    let bufferFrames: UInt32
    /// How far back a new route can start.
    let replayFrames: UInt32

    init?(returnID: AudioObjectID, slots: Int) {
        guard let unit = IOUnit(deviceID: returnID) else { return nil }
        let rate = unit.sampleRate
        let pairs = min(slots, Int(CP_IO_MAX_PAIRS), returnID.channelCount(scope: kAudioObjectPropertyScopeInput) / 2)
        guard rate > 0, pairs > 0 else { return nil }
        // Longer than headphones take to wake, rounded up to a power of two.
        let history = UInt32(rate * 1.2)
        var sources: [OpaquePointer] = []
        for _ in 0..<pairs {
            guard let source = cp_source_create_with_history(history) else {
                sources.forEach { cp_source_destroy($0) }
                return nil
            }
            sources.append(source)
        }
        for (pair, source) in sources.enumerated() { cp_io_set_pair_source(unit.io, UInt32(pair), source) }

        self.unit = unit
        self.sources = sources
        sampleRate = rate
        bufferFrames = unit.bufferFrames
        replayFrames = history
    }

    func start() -> Bool { unit.start() }

    /// `false` when the Return changed its sample rate or buffer size.
    var isCurrent: Bool { unit.sampleRate == sampleRate && unit.bufferFrames == bufferFrames }

    deinit {
        unit.stop()
        sources.forEach { cp_source_destroy($0) }
    }
}

/// A source being captured: an app through a tap, an input device, or one
/// app's slot of the Return.
final class CaptureUnit: @unchecked Sendable {
    struct Route {
        let route: OpaquePointer
        let sink: SinkUnit
    }

    let id: EndpointID
    let source: OpaquePointer
    let unit: IOUnit
    let tap: ProcessTap?
    let inputUID: String?
    private(set) var sampleRate: Double
    /// The device's buffer size the routes were cushioned for.
    private(set) var bufferFrames: UInt32
    var routes: [String: Route] = [:]
    /// The recording of the Return a slot's capture borrows its source and
    /// unit from, and keeps running.
    private let shared: ReturnCapture?
    /// How far back a new route starts (`cp_route_create_replaying`).
    private let replayFrames: UInt32

    /// Captures an app through its tap.
    init?(id: EndpointID, tap: ProcessTap) {
        guard let unit = IOUnit(deviceID: tap.aggregateID) else { return nil }
        let rate = unit.sampleRate
        guard rate > 0, let source = cp_source_create() else { return nil }
        cp_io_set_input_channels(unit.io, 0, 1)
        cp_io_set_source(unit.io, source)

        self.id = id
        self.source = source
        self.tap = tap
        self.unit = unit
        inputUID = nil
        sampleRate = rate
        bufferFrames = unit.bufferFrames
        shared = nil
        replayFrames = 0
    }

    /// Captures one app's pair of channels on the driver's Return: what it
    /// plays into Crosspoint's output device.
    init?(id: EndpointID, shared: ReturnCapture, slot: Int) {
        guard slot >= 0, slot < shared.sources.count else { return nil }
        self.id = id
        source = shared.sources[slot]
        tap = nil
        unit = shared.unit
        inputUID = CrosspointDriver.returnUID
        sampleRate = shared.sampleRate
        bufferFrames = shared.bufferFrames
        self.shared = shared
        replayFrames = shared.replayFrames
    }

    /// Captures an input device.
    init?(id: EndpointID, inputUID: String) {
        guard let deviceID = AudioObjectID.device(forUID: inputUID),
              let unit = IOUnit(deviceID: deviceID)
        else { return nil }
        let channels = deviceID.channelCount(scope: kAudioObjectPropertyScopeInput)
        let rate = unit.sampleRate
        guard channels > 0, rate > 0, let source = cp_source_create() else { return nil }
        cp_io_set_input_channels(unit.io, 0, channels > 1 ? 1 : 0)
        cp_io_set_source(unit.io, source)

        self.id = id
        self.source = source
        self.tap = nil
        self.unit = unit
        self.inputUID = inputUID
        sampleRate = rate
        bufferFrames = unit.bufferFrames
        shared = nil
        replayFrames = 0
    }

    func start() -> Bool { unit.start() }

    /// `false` when the underlying device changed and routes must be rebuilt.
    var isCurrent: Bool {
        if let inputUID, AudioObjectID.device(forUID: inputUID) != unit.deviceID { return false }
        return unit.sampleRate == sampleRate && unit.bufferFrames == bufferFrames
    }

    /// The device that clocked this tap was unplugged; it has to be rebuilt.
    var lostClock: Bool { tap?.lostClock ?? false }

    /// IO cycles delivered so far.
    var cycles: UInt64 { cp_io_cycles(unit.io) }

    func setChannelMode(_ mode: ChannelMode) {
        let value: cp_channel_mode = switch mode {
        case .stereo: CP_CHANNELS_STEREO
        case .mono: CP_CHANNELS_MONO
        case .left: CP_CHANNELS_LEFT
        case .right: CP_CHANNELS_RIGHT
        }
        cp_source_set_channel_mode(source, value)
    }

    func connect(to sink: SinkUnit, gain: Float) {
        if let existing = routes[sink.key] {
            if existing.sink === sink {
                cp_route_set_gain(existing.route, gain)
                return
            }
            disconnect(sink.key)
        }
        // Cushion: one buffer of each side plus 5 ms for scheduling jitter.
        let ratio = sampleRate / sink.sampleRate
        let target = Double(bufferFrames) + Double(sink.bufferFrames) * ratio + sampleRate * 0.005
        guard let route = cp_route_create_replaying(sampleRate, sink.sampleRate, UInt32(target), replayFrames) else { return }
        cp_route_set_gain(route, gain)
        guard cp_sink_attach(sink.sink, route) == 0 else {
            cp_route_destroy(route)
            log.error("No free route slot on \(sink.key, privacy: .public)")
            return
        }
        guard cp_source_attach(source, route) == 0 else {
            // The output's audio thread may already be reading the route.
            cp_sink_detach(sink.sink, route)
            cp_io_wait_cycle(sink.unit.io)
            cp_route_destroy(route)
            log.error("No free route slot for \(self.id.rawValue, privacy: .public)")
            return
        }
        routes[sink.key] = Route(route: route, sink: sink)
    }

    /// How each route is carried right now, for the status report.
    var routeReport: [String] {
        routes.sorted { $0.key < $1.key }.map { key, entry in
            let losses = cp_route_lock_losses(entry.route)
            let underruns = cp_route_underruns(entry.route)
            var line = "to \(key): "
            if sampleRate != entry.sink.sampleRate {
                line += "resampled, \(Int(sampleRate)) to \(Int(entry.sink.sampleRate)) Hz"
            } else if cp_route_is_exact(entry.route) == 1 {
                line += "every sample unchanged at \(Int(sampleRate)) Hz"
            } else {
                line += "resampled at \(Int(sampleRate)) Hz to follow the other clock"
            }
            if losses > 0 { line += ", clocks drifted apart \(losses)x" }
            if underruns > 0 { line += ", ran dry \(underruns)x" }
            return line
        }
    }

    func disconnect(_ sinkKey: String) {
        guard let entry = routes.removeValue(forKey: sinkKey) else { return }
        cp_source_detach(source, entry.route)
        cp_sink_detach(entry.sink.sink, entry.route)
        // Both audio threads may still be inside a cycle that saw the route.
        cp_io_wait_cycle(unit.io)
        cp_io_wait_cycle(entry.sink.unit.io)
        cp_route_destroy(entry.route)
    }

    func disconnectAll() {
        for key in Array(routes.keys) { disconnect(key) }
    }

    /// Adopts the current sample rate and buffer size after `isCurrent`
    /// turned false for an app.
    func refreshFormat() {
        disconnectAll()
        sampleRate = unit.sampleRate
        bufferFrames = unit.bufferFrames
    }

    var peak: Float { cp_source_take_peak(source) }

    /// Changes whenever the capture carried sound since it was last read.
    var heard: UInt64 { cp_source_heard(source) }

    deinit {
        disconnectAll()
        if shared != nil {
            // The slot's source stays with the Return's recording.
            cp_source_set_channel_mode(source, CP_CHANNELS_STEREO)
        } else {
            unit.stop()
            cp_source_destroy(source)
        }
    }
}
