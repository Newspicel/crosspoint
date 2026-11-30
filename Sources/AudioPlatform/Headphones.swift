import CoreBluetooth
import Foundation
import IOBluetooth

/// What Bluetooth headphones report about themselves, beyond audio.
public struct HeadphoneStatus: Equatable, Sendable {
    public enum ListeningMode: Int, Sendable, CaseIterable {
        case off = 1
        case noiseCancellation = 2
        case transparency = 3
        case adaptive = 4

        public var title: String {
            switch self {
            case .off: "Off"
            case .noiseCancellation: "Noise Cancellation"
            case .transparency: "Transparency"
            case .adaptive: "Adaptive"
            }
        }
    }

    /// `nil` when the headphones report a mode this app does not know.
    public var mode: ListeningMode?
    /// Empty when the headphones have no listening modes.
    public var availableModes: [ListeningMode]
    /// Percent, where the headphones report it.
    public var batteryLeft: Int?
    public var batteryRight: Int?
    public var batteryCase: Int?
    public var batterySingle: Int?

    public init(mode: ListeningMode?, availableModes: [ListeningMode], batteryLeft: Int? = nil,
                batteryRight: Int? = nil, batteryCase: Int? = nil, batterySingle: Int? = nil) {
        self.mode = mode
        self.availableModes = availableModes
        self.batteryLeft = batteryLeft
        self.batteryRight = batteryRight
        self.batteryCase = batteryCase
        self.batterySingle = batterySingle
    }
}

/// Listening mode and battery of AirPods and similar headphones.
///
/// macOS has no public interface for these. The values come from the
/// Bluetooth framework's own device object, read by name at run time; if a
/// future macOS drops them, the controls simply do not appear.
public enum Headphones {
    /// Bluetooth access, which macOS asks for the first time it is used.
    public static var permission: PermissionStatus {
        switch CBCentralManager.authorization {
        case .allowedAlways: .authorized
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    /// Core Audio names a Bluetooth device after its address:
    /// `AA-BB-CC-DD-EE-FF:output`.
    static func address(fromDeviceUID uid: String) -> String? {
        let address = uid.split(separator: ":").first.map(String.init) ?? uid
        let parts = address.split(separator: "-")
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return address
    }

    private static func device(forDeviceUID uid: String) -> IOBluetoothDevice? {
        guard let address = address(fromDeviceUID: uid),
              let device = IOBluetoothDevice(addressString: address), device.isConnected()
        else { return nil }
        return device
    }

    private static func number(_ device: IOBluetoothDevice, _ key: String) -> Int? {
        guard device.responds(to: NSSelectorFromString(key)) else { return nil }
        return (device.value(forKey: key) as? NSNumber)?.intValue
    }

    /// The first call makes macOS ask for Bluetooth access. Returns `nil`
    /// for anything that is not a connected Bluetooth headphone.
    public static func status(forDeviceUID uid: String) -> HeadphoneStatus? {
        guard let device = device(forDeviceUID: uid) else { return nil }
        var modes: [HeadphoneStatus.ListeningMode] = []
        let cancels = number(device, "isANCSupported") == 1
        let passes = number(device, "isTransparencySupported") == 1
        if cancels || passes {
            modes.append(.off)
            if passes { modes.append(.transparency) }
            // Adaptive needs both, and exists on the in-ear models only.
            if cancels, passes, !(device.name ?? "").localizedCaseInsensitiveContains("max") { modes.append(.adaptive) }
            if cancels { modes.append(.noiseCancellation) }
        }
        func battery(_ key: String) -> Int? {
            guard let value = number(device, key), value > 0, value <= 100 else { return nil }
            return value
        }
        return HeadphoneStatus(
            mode: number(device, "listeningMode").flatMap(HeadphoneStatus.ListeningMode.init(rawValue:)),
            availableModes: modes,
            batteryLeft: battery("batteryPercentLeft"),
            batteryRight: battery("batteryPercentRight"),
            batteryCase: battery("batteryPercentCase"),
            batterySingle: battery("batteryPercentSingle"))
    }

    public static func setListeningMode(_ mode: HeadphoneStatus.ListeningMode, forDeviceUID uid: String) {
        guard let device = device(forDeviceUID: uid),
              device.responds(to: NSSelectorFromString("setListeningMode:"))
        else { return }
        device.setValue(NSNumber(value: UInt8(mode.rawValue)), forKey: "listeningMode")
    }
}
