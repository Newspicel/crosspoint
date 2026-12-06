import AudioToolbox
import CoreAudio
import Foundation
import RouteCore

/// Names shared with the driver (see `Driver/CrosspointDriver.c`).
public enum CrosspointDriver {
    /// The microphone other apps record from.
    public static let microphoneUID = "CrosspointMic:0"
    /// The hidden device the mixes are written into, two channels per slot.
    public static let feedUID = "CrosspointFeed:0"
    /// The output device apps play into while Crosspoint runs ("Crosspoint").
    public static let outputUID = "CrosspointOutput:0"
    /// The hidden device that hands their sound to Crosspoint, two channels
    /// per playing app.
    public static let returnUID = "CrosspointReturn:0"
    /// UID prefix of the private aggregate devices that carry our taps.
    static let tapAggregatePrefix = "Crosspoint-Tap-"
    /// Custom property of the feed device: which process reads which slot.
    static let slotMapSelector: AudioObjectPropertySelector = 0x6370_736C   // 'cpsl'
    /// Custom property of the output device: which process plays on which
    /// slot of the Return, and whether it plays right now.
    static let appSlotsSelector: AudioObjectPropertySelector = 0x6370_616D  // 'cpam'
    /// Custom property of the output device: the latency Crosspoint adds on
    /// the way to the real output, in frames, reported to the apps.
    static let latencySelector: AudioObjectPropertySelector = 0x6370_6C74   // 'cplt'

    static func isOwnDevice(_ uid: String) -> Bool {
        ["CrosspointMic:", "CrosspointFeed:", "CrosspointOutput:", "CrosspointReturn:"].contains { uid.hasPrefix($0) }
    }

    /// The processes playing into the output device, each with its slot.
    static func appSlots(of output: AudioObjectID) -> [BusSlot] {
        var address = address(appSlotsSelector)
        var size = UInt32(MemoryLayout<Unmanaged<CFData>?>.size)
        var value: Unmanaged<CFData>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(output, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let data = value?.takeRetainedValue() as Data? else { return [] }
        let numbers = data.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
        return stride(from: 0, to: numbers.count - 2, by: 3).map {
            BusSlot(pid: pid_t(numbers[$0]), slot: Int(numbers[$0 + 1]), playing: numbers[$0 + 2] != 0)
        }
    }

    /// Tells the apps how late their sound reaches the speaker, so video
    /// players keep picture and sound together.
    @discardableResult
    static func setLatency(_ frames: Int, of output: AudioObjectID) -> Bool {
        var address = address(latencySelector)
        var value = NSNumber(value: Int32(clamping: frames)) as CFNumber
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(output, &address, 0, nil, UInt32(MemoryLayout<CFNumber>.size), $0)
        }
        if status != noErr { log.error("Setting the output latency failed: \(status)") }
        return status == noErr
    }

    /// Tells the driver which recording process gets which slot. The value
    /// is a list of (pid, slot) pairs of 32-bit integers.
    @discardableResult
    static func setSlotMap(_ map: [(pid: pid_t, slot: Int)], feed: AudioObjectID) -> Bool {
        var bytes = Data()
        for entry in map {
            var pid = Int32(entry.pid)
            var slot = Int32(entry.slot)
            bytes.append(Data(bytes: &pid, count: 4))
            bytes.append(Data(bytes: &slot, count: 4))
        }
        var address = address(slotMapSelector)
        var value = bytes as CFData
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(feed, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
        }
        if status != noErr { log.error("Setting the slot map failed: \(status)") }
        return status == noErr
    }
}

struct DeviceSnapshot {
    /// Core Audio IDs of `outputs`, for listening to their volume.
    var outputIDs: [AudioObjectID] = []
    var outputs: [DeviceInfo] = []
    var inputs: [DeviceInfo] = []
    var virtualMic: VirtualMic?
    /// A driver from before per-app mixes or the output device is installed.
    var driverNeedsUpdate = false
    /// The driver's Return device: there is an output device to offer.
    var returnID: AudioObjectID?
    var defaultOutputUID: String?
    var defaultInputUID: String?
}

enum DeviceCatalog {
    static func snapshot() -> DeviceSnapshot {
        var snapshot = DeviceSnapshot()
        let ids = AudioObjectID.system.readArray(kAudioHardwarePropertyDevices, of: AudioObjectID.self)
        for id in ids {
            guard let uid = id.readString(kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(CrosspointDriver.tapAggregatePrefix),
                  id.read(kAudioDevicePropertyDeviceIsAlive, default: UInt32(1)) != 0
            else { continue }
            let isBus = CrosspointDriver.isOwnDevice(uid)
            var info = DeviceInfo(
                uid: uid,
                name: id.readString(kAudioObjectPropertyName) ?? uid,
                kind: kind(of: id),
                inputChannels: id.channelCount(scope: kAudioObjectPropertyScopeInput),
                outputChannels: id.channelCount(scope: kAudioObjectPropertyScopeOutput),
                sampleRate: id.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000)),
                isCrosspointBus: isBus)
            // Crosspoint's own output is not a place to send anything to.
            if info.outputChannels > 0, !isBus {
                info.volume = DeviceVolume.volume(of: id).map(Double.init)
                info.isMuted = DeviceVolume.isMuted(id)
                snapshot.outputs.append(info)
                snapshot.outputIDs.append(id)
                // The input side of the same device does not carry them.
                info.volume = nil
                info.isMuted = false
            }
            if info.inputChannels > 0 { snapshot.inputs.append(info) }
        }

        if let feed = AudioObjectID.device(forUID: CrosspointDriver.feedUID),
           let microphone = snapshot.inputs.first(where: { $0.uid == CrosspointDriver.microphoneUID }) {
            let channels = feed.channelCount(scope: kAudioObjectPropertyScopeOutput)
            if channels >= 4 {
                snapshot.virtualMic = VirtualMic(feedUID: CrosspointDriver.feedUID, microphoneUID: microphone.uid,
                                                 name: microphone.name, slots: channels / 2)
            } else {
                // The first driver: one shared stereo mix per device.
                snapshot.driverNeedsUpdate = true
            }
        }

        // Hidden, so not in the device list.
        snapshot.returnID = AudioObjectID.device(forUID: CrosspointDriver.returnUID)
        if snapshot.virtualMic != nil, snapshot.returnID == nil {
            // From before the output device.
            snapshot.driverNeedsUpdate = true
        }

        snapshot.defaultOutputUID = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        snapshot.defaultInputUID = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        return snapshot
    }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> String? {
        let id = AudioObjectID.system.read(selector, default: AudioObjectID.unknown)
        return id == .unknown ? nil : id.readString(kAudioDevicePropertyDeviceUID)
    }

    @discardableResult
    static func setDefault(_ selector: AudioObjectPropertySelector, uid: String) -> Bool {
        guard let id = AudioObjectID.device(forUID: uid) else { return false }
        return AudioObjectID.system.write(selector, value: id) == noErr
    }

    private static func kind(of id: AudioObjectID) -> DeviceKind {
        switch id.read(kAudioDevicePropertyTransportType, default: UInt32(0)) {
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI: .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: .display
        case kAudioDeviceTransportTypeAirPlay: .airPlay
        case kAudioDeviceTransportTypeVirtual: .virtual
        case kAudioDeviceTransportTypeAggregate: .aggregate
        default: .other
        }
    }
}

/// The output volume a device keeps itself: what the volume keys, Control
/// Center and the AirPods' own controls change. Crosspoint reads and sets
/// the same value, so all of them stay in step.
enum DeviceVolume {
    private static let output = kAudioObjectPropertyScopeOutput
    /// The single volume macOS shows for a device, whatever its channels.
    private static let virtualMain = kAudioHardwareServiceDeviceProperty_VirtualMainVolume

    /// Properties to listen to for changes, as (selector, element).
    static let watched: [(AudioObjectPropertySelector, AudioObjectPropertyElement)] = [
        (virtualMain, kAudioObjectPropertyElementMain),
        (kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain),
        (kAudioDevicePropertyVolumeScalar, 1),
        (kAudioDevicePropertyMute, kAudioObjectPropertyElementMain),
    ]

    private static func has(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = address(selector, output, element)
        return AudioObjectHasProperty(id, &address)
    }

    private static func read(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             _ element: AudioObjectPropertyElement) -> Float32? {
        var address = address(selector, output, element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    @discardableResult
    private static func write(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                              _ element: AudioObjectPropertyElement, _ value: Float32) -> Bool {
        var address = address(selector, output, element)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr, settable.boolValue else { return false }
        var value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    /// `nil` when the device has no volume control.
    static func volume(of id: AudioObjectID) -> Float32? {
        if has(id, virtualMain), let value = read(id, virtualMain, kAudioObjectPropertyElementMain) { return value }
        if has(id, kAudioDevicePropertyVolumeScalar),
           let value = read(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain) { return value }
        let channels = [1, 2].compactMap { element -> Float32? in
            has(id, kAudioDevicePropertyVolumeScalar, element) ? read(id, kAudioDevicePropertyVolumeScalar, element) : nil
        }
        return channels.isEmpty ? nil : channels.reduce(0, +) / Float32(channels.count)
    }

    static func setVolume(_ volume: Float32, of id: AudioObjectID) {
        let value = min(max(volume, 0), 1)
        if has(id, virtualMain), write(id, virtualMain, kAudioObjectPropertyElementMain, value) { return }
        if has(id, kAudioDevicePropertyVolumeScalar),
           write(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain, value) { return }
        for element: AudioObjectPropertyElement in [1, 2] where has(id, kAudioDevicePropertyVolumeScalar, element) {
            write(id, kAudioDevicePropertyVolumeScalar, element, value)
        }
    }

    static func hasMute(_ id: AudioObjectID) -> Bool {
        has(id, kAudioDevicePropertyMute)
    }

    static func isMuted(_ id: AudioObjectID) -> Bool {
        guard has(id, kAudioDevicePropertyMute) else { return false }
        return id.read(kAudioDevicePropertyMute, scope: output, default: UInt32(0)) != 0
    }

    static func setMuted(_ muted: Bool, of id: AudioObjectID) {
        guard has(id, kAudioDevicePropertyMute) else { return }
        id.write(kAudioDevicePropertyMute, scope: output, value: UInt32(muted ? 1 : 0))
    }
}

/// Exclusive access to a device ("hog mode"). While Crosspoint holds it, no
/// other process can start audio on that device. Taking it does not open the
/// device, so headphones stay in their high-quality mode.
enum DeviceLock {
    static func owner(of id: AudioObjectID) -> pid_t {
        id.read(kAudioDevicePropertyHogMode, default: pid_t(-1))
    }

    /// Takes the device unless another process already holds it.
    @discardableResult
    static func take(_ id: AudioObjectID) -> Bool {
        let current = owner(of: id)
        if current == getpid() { return true }
        guard current == -1 else { return false }
        return id.write(kAudioDevicePropertyHogMode, value: getpid()) == noErr
    }

    static func release(_ id: AudioObjectID) {
        guard owner(of: id) == getpid() else { return }
        id.write(kAudioDevicePropertyHogMode, value: pid_t(-1))
    }
}
