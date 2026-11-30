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
            let info = DeviceInfo(
                uid: uid,
                name: id.readString(kAudioObjectPropertyName) ?? uid,
                kind: kind(of: id),
                inputChannels: id.channelCount(scope: kAudioObjectPropertyScopeInput),
                outputChannels: id.channelCount(scope: kAudioObjectPropertyScopeOutput),
                sampleRate: id.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000)),
                isCrosspointBus: isBus)
            // The feed side of a bus is hidden, but be safe if it ever shows up.
            if info.outputChannels > 0, !isBus { snapshot.outputs.append(info) }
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
