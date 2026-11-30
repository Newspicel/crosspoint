import AudioToolbox
import CoreAudio
import Foundation
import RouteCore

/// Names shared with the driver (see `Driver/CrosspointDriver.c`).
public enum CrosspointDriver {
    public static let busCount = 2
    public static func microphoneUID(_ bus: Int) -> String { "CrosspointMic:\(bus)" }
    public static func feedUID(_ bus: Int) -> String { "CrosspointFeed:\(bus)" }
    /// UID prefix of the private aggregate devices that carry our taps.
    static let tapAggregatePrefix = "Crosspoint-Tap-"
}

struct DeviceSnapshot {
    /// Core Audio IDs of `outputs`, for listening to their volume.
    var outputIDs: [AudioObjectID] = []
    var outputs: [DeviceInfo] = []
    var inputs: [DeviceInfo] = []
    var buses: [VirtualBus] = []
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
            let isBus = uid.hasPrefix("CrosspointMic:") || uid.hasPrefix("CrosspointFeed:")
            var info = DeviceInfo(
                uid: uid,
                name: id.readString(kAudioObjectPropertyName) ?? uid,
                kind: kind(of: id),
                inputChannels: id.channelCount(scope: kAudioObjectPropertyScopeInput),
                outputChannels: id.channelCount(scope: kAudioObjectPropertyScopeOutput),
                sampleRate: id.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000)),
                isCrosspointBus: isBus)
            // The feed side of a bus is hidden, but be safe if it ever shows up.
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

        for bus in 0..<CrosspointDriver.busCount {
            let microphone = CrosspointDriver.microphoneUID(bus)
            let feed = CrosspointDriver.feedUID(bus)
            guard AudioObjectID.device(forUID: feed) != nil,
                  let info = snapshot.inputs.first(where: { $0.uid == microphone })
            else { continue }
            snapshot.buses.append(VirtualBus(feedUID: feed, microphoneUID: microphone, name: info.name))
        }

        snapshot.defaultOutputUID = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        snapshot.defaultInputUID = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        return snapshot
    }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> String? {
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
